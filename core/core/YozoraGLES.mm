#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>

#include "YozoraGLES.h"
#include "yozora_log.h"
#include "yozora_budget.h"
#include "include/core/SkCanvas.h"
#include "include/core/SkImageGenerator.h"
#include "include/core/SkPixmap.h"
#include "include/core/SkSurface.h"
#include "include/gpu/ganesh/GrBackendSurface.h"
#include "include/gpu/ganesh/GrContextOptions.h"
#include "include/gpu/ganesh/GrDirectContext.h"
#include "include/gpu/ganesh/SkSurfaceGanesh.h"
#include "include/gpu/ganesh/gl/GrGLAssembleInterface.h"
#include "include/gpu/ganesh/gl/GrGLBackendSurface.h"
#include "include/gpu/ganesh/gl/GrGLDirectContext.h"
#include "include/gpu/ganesh/gl/GrGLInterface.h"
#include "include/gpu/ganesh/gl/GrGLTypes.h"
#include "include/private/chromium/GrPromiseImageTexture.h"
#include "include/private/chromium/SkImageChromium.h"
#include "include/private/chromium/GrDeferredDisplayListRecorder.h"
#include <dlfcn.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <functional>
#include <vector>

#ifndef GR_GL_RGBA8
#define GR_GL_RGBA8 0x8058
#endif

namespace {

struct ScopeExit {
    std::function<void()> function;
    ~ScopeExit() { function(); }
};

dispatch_queue_t gpuQueue()
{
    static dispatch_queue_t queue = dispatch_queue_create("com.sqmrak.yozora.gles", DISPATCH_QUEUE_SERIAL);
    return queue;
}

using GetIOSurfaceFn = void* (*)(CVPixelBufferRef);
using IOSurfaceGetUseCountFn = int32_t (*)(void*);

// pooled IOSurface-backed CVPixelBuffer; baseline retain/use counts are captured after the first
// CVOpenGLESTextureCache binding because CoreVideo holds 1 IOSurface use count and textureCache
// retains the IOSurface once on iOS 8
struct SurfaceSlot {
    CVPixelBufferRef pixelBuffer { nullptr };
    void* ioSurface { nullptr };
    int width { 0 };
    int height { 0 };
    size_t bytes { 0 };
    CFIndex baseBufferRetainCount { 1 };
    CFIndex baseSurfaceRetainCount { 1 };
    int32_t baseUseCount { 1 };
};

std::atomic<bool> allowed { false };
// hybrid CPU+GPU concurrency: while one raster thread is driving SGX543, a sibling raster thread
// paints its tile on CPU in parallel instead of blocking idle on gpuQueue()
std::atomic<bool> gpuBusy { false };
std::atomic<unsigned long long> paintedTiles { 0 };
std::atomic<unsigned long long> fallenTiles { 0 };
std::atomic<int> readyState { 3 };
std::atomic<unsigned long long> heldBytes { 0 };

EAGLContext* eaglContext { nil };
CVOpenGLESTextureCacheRef textureCache { nullptr };
sk_sp<GrDirectContext> context;
GrSurfaceCharacterization format;
std::vector<SurfaceSlot> surfaces;
size_t allocated { 0 };
bool unavailable { false };
std::chrono::steady_clock::time_point resumeAt;

void* glesLibrary { nullptr };
void* ioSurfaceLibrary { nullptr };
GetIOSurfaceFn getIOSurfaceFn { nullptr };
IOSurfaceGetUseCountFn ioSurfaceGetUseCountFn { nullptr };

struct ScopedEAGL {
    bool active { false };
    explicit ScopedEAGL(EAGLContext* ctx)
    {
        if (ctx)
            active = [EAGLContext setCurrentContext:ctx] != NO;
    }
    ~ScopedEAGL()
    {
        if (active)
            [EAGLContext setCurrentContext:nil];
    }
};

void releaseSlot(SurfaceSlot& slot)
{
    if (slot.pixelBuffer) {
        CVPixelBufferRelease(slot.pixelBuffer);
        slot.pixelBuffer = nullptr;
    }
    slot.ioSurface = nullptr;
}

bool idle(const SurfaceSlot& slot)
{
    if (!slot.pixelBuffer || !slot.ioSurface)
        return true;
    // SurfaceImage retains pixelBuffer, CALayer.contents retains ioSurface, and WindowServer bumps useCount
    if (CFGetRetainCount(slot.pixelBuffer) > slot.baseBufferRetainCount)
        return false;
    if (CFGetRetainCount(static_cast<CFTypeRef>(slot.ioSurface)) > slot.baseSurfaceRetainCount)
        return false;
    if (ioSurfaceGetUseCountFn && ioSurfaceGetUseCountFn(slot.ioSurface) > slot.baseUseCount)
        return false;
    return true;
}

void trim(bool recreateCache)
{
    if (textureCache)
        CVOpenGLESTextureCacheFlush(textureCache, 0);
    for (auto it = surfaces.begin(); it != surfaces.end();) {
        if (!idle(*it)) {
            ++it;
            continue;
        }
        allocated = allocated >= it->bytes ? allocated - it->bytes : 0;
        releaseSlot(*it);
        it = surfaces.erase(it);
    }
    heldBytes = allocated;
    if (recreateCache && surfaces.empty() && textureCache && eaglContext) {
        CFRelease(textureCache);
        textureCache = nullptr;
        CVOpenGLESTextureCacheCreate(kCFAllocatorDefault, nullptr, eaglContext, nullptr, &textureCache);
    }
}

SurfaceSlot* findByIOSurface(void* ioSurface)
{
    if (!ioSurface)
        return nullptr;
    for (auto& slot : surfaces) {
        if (slot.ioSurface == ioSurface)
            return &slot;
    }
    return nullptr;
}

CVOpenGLESTextureRef bindTexture(const SurfaceSlot& slot, GrBackendTexture* outBackend)
{
    if (!textureCache)
        return nullptr;
    CVOpenGLESTextureRef cvTex = nullptr;
    CVReturn status = CVOpenGLESTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, slot.pixelBuffer, nullptr,
        GL_TEXTURE_2D, GL_RGBA, slot.width, slot.height, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0, &cvTex);
    if (status != kCVReturnSuccess || !cvTex)
        return nullptr;
    GLuint texID = CVOpenGLESTextureGetName(cvTex);
    glBindTexture(GL_TEXTURE_2D, texID);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glBindTexture(GL_TEXTURE_2D, 0);
    if (context)
        context->resetContext(kTextureBinding_GrGLBackendState);
    if (outBackend) {
        GrGLTextureInfo info;
        info.fTarget = GL_TEXTURE_2D;
        info.fID = texID;
        info.fFormat = GR_GL_RGBA8;
        *outBackend = GrBackendTextures::MakeGL(slot.width, slot.height, skgpu::Mipmapped::kNo, info);
    }
    return cvTex;
}

SurfaceSlot* acquire(int width, int height, size_t budget, void* excludeSurface)
{
    if (textureCache)
        CVOpenGLESTextureCacheFlush(textureCache, 0);
    for (auto& slot : surfaces) {
        if (slot.width == width && slot.height == height && slot.ioSurface != excludeSurface && idle(slot))
            return &slot;
    }
    size_t row = (static_cast<size_t>(width) * 4 + 63) & ~static_cast<size_t>(63);
    if (!row || static_cast<size_t>(height) > budget / row)
        return nullptr;
    size_t estimate = row * static_cast<size_t>(height);
    if (estimate > budget)
        return nullptr;
    if (allocated > budget - estimate)
        trim(false);
    if (allocated > budget - estimate)
        return nullptr;

    NSDictionary* attrs = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSDictionary dictionary], (id)kCVPixelBufferIOSurfacePropertiesKey,
        [NSNumber numberWithBool:YES], (id)kCVPixelBufferOpenGLESCompatibilityKey,
        nil];
    CVPixelBufferRef pb = nullptr;
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            (CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb)
        return nullptr;

    void* ioSurface = getIOSurfaceFn ? getIOSurfaceFn(pb) : nullptr;
    if (!ioSurface) {
        CVPixelBufferRelease(pb);
        return nullptr;
    }
    size_t actualBytes = CVPixelBufferGetBytesPerRow(pb) * static_cast<size_t>(height);
    if (actualBytes > budget || allocated > budget - actualBytes) {
        CVPixelBufferRelease(pb);
        return nullptr;
    }

    SurfaceSlot slot;
    slot.pixelBuffer = pb;
    slot.ioSurface = ioSurface;
    slot.width = width;
    slot.height = height;
    slot.bytes = actualBytes;

    // bind once before recording baseline counts so CoreVideo's textureCache retain is included
    CVOpenGLESTextureRef primeTex = bindTexture(slot, nullptr);
    if (!primeTex) {
        CVPixelBufferRelease(pb);
        return nullptr;
    }
    CFRelease(primeTex);
    CVOpenGLESTextureCacheFlush(textureCache, 0);

    slot.baseBufferRetainCount = CFGetRetainCount(pb);
    slot.baseSurfaceRetainCount = CFGetRetainCount(static_cast<CFTypeRef>(ioSurface));
    slot.baseUseCount = ioSurfaceGetUseCountFn ? ioSurfaceGetUseCountFn(ioSurface) : 1;

    allocated += actualBytes;
    heldBytes = allocated;
    surfaces.push_back(slot);
    return &surfaces.back();
}

// snapshots and CPU partial paints read the shared storage only when Skia requests pixels
class SurfaceImage final : public SkImageGenerator {
public:
    SurfaceImage(const SkImageInfo& info, CVPixelBufferRef buffer)
        : SkImageGenerator(info), m_buffer(CVPixelBufferRetain(buffer)) { }
    ~SurfaceImage() override
    {
        if (m_buffer)
            CVPixelBufferRelease(m_buffer);
    }
private:
    bool onGetPixels(const SkImageInfo& info, void* dst, size_t stride, const Options&) override
    {
        if (!m_buffer || CVPixelBufferLockBaseAddress(m_buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
            return false;
        SkPixmap pixels(getInfo(), CVPixelBufferGetBaseAddress(m_buffer), CVPixelBufferGetBytesPerRow(m_buffer));
        bool copied = pixels.addr() && pixels.readPixels(info, dst, stride);
        bool unlocked = CVPixelBufferUnlockBaseAddress(m_buffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess;
        return unlocked && copied;
    }
    CVPixelBufferRef m_buffer;
};

bool scanAlpha(CVPixelBufferRef buffer, int width, int height, bool* empty, bool* opaque)
{
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return false;
    auto* base = static_cast<const uint8_t*>(CVPixelBufferGetBaseAddress(buffer));
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    bool visible = false;
    bool translucent = false;
    for (int y = 0; base && y < height && !(visible && translucent); ++y) {
        const uint8_t* row = base + y * stride;
        for (int x = 0; x < width; ++x) {
            uint8_t alpha = row[x * 4 + 3];
            visible |= alpha != 0;
            translucent |= alpha != 255;
        }
    }
    bool unlocked = CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess;
    *empty = !visible;
    *opaque = !translucent;
    return base && unlocked;
}

bool prepare(size_t budget, size_t scratch)
{
    if (!allowed || unavailable || std::chrono::steady_clock::now() < resumeAt)
        return false;
    if (context)
        return true;

    const char* step = "symbols";
    getIOSurfaceFn = reinterpret_cast<GetIOSurfaceFn>(dlsym(RTLD_DEFAULT, "CVPixelBufferGetIOSurface"));
    if (!ioSurfaceLibrary)
        ioSurfaceLibrary = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
    if (ioSurfaceLibrary)
        ioSurfaceGetUseCountFn = reinterpret_cast<IOSurfaceGetUseCountFn>(dlsym(ioSurfaceLibrary, "IOSurfaceGetUseCount"));

    if (getIOSurfaceFn) {
        step = "EAGLContext";
        eaglContext = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    }
    if (eaglContext) {
        ScopedEAGL current(eaglContext);
        if (current.active) {
            step = "CVOpenGLESTextureCache";
            if (CVOpenGLESTextureCacheCreate(kCFAllocatorDefault, nullptr, eaglContext, nullptr, &textureCache) == kCVReturnSuccess && textureCache) {
                step = "GrGLInterface";
                if (!glesLibrary)
                    glesLibrary = dlopen("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_LAZY);
                auto interface = GrGLMakeAssembledGLESInterface(glesLibrary, [](void* lib, const char* name) -> GrGLFuncPtr {
                    void* sym = lib ? dlsym(lib, name) : nullptr;
                    if (!sym)
                        sym = dlsym(RTLD_DEFAULT, name);
                    return reinterpret_cast<GrGLFuncPtr>(sym);
                });
                if (interface) {
                    step = "Ganesh GL context";
                    GrContextOptions opts;
                    opts.fShaderCacheStrategy = GrContextOptions::ShaderCacheStrategy::kBackendSource;
                    context = GrDirectContexts::MakeGL(interface, opts);
                }
            }
            if (context) {
                context->setResourceCacheLimit(scratch);
                step = "CVPixelBuffer IOSurface";
                SurfaceSlot* slot = acquire(16, 16, budget, nullptr);
                if (slot) {
                    step = "wrapped GL surface";
                    GrBackendTexture backend;
                    CVOpenGLESTextureRef cvTex = bindTexture(*slot, &backend);
                    auto surface = cvTex ? SkSurfaces::WrapBackendTexture(context.get(), backend, kTopLeft_GrSurfaceOrigin, 1,
                        kRGBA_8888_SkColorType, nullptr, nullptr) : nullptr;
                    if (surface) {
                        step = "surface characterization";
                        bool ok = surface->characterize(&format);
                        surface.reset();
                        CFRelease(cvTex);
                        CVOpenGLESTextureCacheFlush(textureCache, 0);
                        // drop the tiny 16x16 probe slot right away
                        trim(false);
                        if (ok) {
                            readyState = 1;
                            const char* renderer = reinterpret_cast<const char*>(glGetString(GL_RENDERER));
                            yozora_log(YOZORA_LOG_INFO, "raster", "OpenGL ES tiles ready on %s (surface %zu, scratch %zu)",
                                renderer ? renderer : "unknown", budget, scratch);
                            return true;
                        }
                    } else if (cvTex) {
                        CFRelease(cvTex);
                    }
                }
            }
        }
    }

    if (eaglContext) {
        ScopedEAGL current(eaglContext);
        context.reset();
        trim(false);
        if (textureCache) {
            CFRelease(textureCache);
            textureCache = nullptr;
        }
    }
    [eaglContext release];
    eaglContext = nil;
    unavailable = true;
    readyState = 2;
    yozora_log(YOZORA_LOG_INFO, "raster", "OpenGL ES tiles unavailable: step '%s' failed (surface budget %zu)", step, budget);
    return false;
}

void glesBudgets(size_t rasterBudget, size_t* surfaceBudget, size_t* scratchBudget)
{
    yozora_metal_budget(rasterBudget, surfaceBudget, scratchBudget);
    // keep 512 MB armv7 devices comfortably clear of Jetsam while recycling pooled surfaces cleanly
    if (rasterBudget <= 24 * 1024 * 1024) {
        *surfaceBudget = std::min(*surfaceBudget, static_cast<size_t>(12 * 1024 * 1024));
        *scratchBudget = std::min(*scratchBudget, static_cast<size_t>(4 * 1024 * 1024));
    }
}

} // namespace

void yozora_gles_set_allowed(int value)
{
    const char* override = std::getenv("YOZORA_GLES");
    if (override && override[0] == '0')
        value = 0;
    allowed.store(value != 0);
    if (!value) {
        // drain any in-flight GL commands before backgrounding so iOS never kills the app in GPUSandbox
        dispatch_sync(gpuQueue(), ^{
            if (eaglContext) {
                ScopedEAGL current(eaglContext);
                if (current.active)
                    glFinish();
            }
        });
    }
}

void yozora_gles_trim()
{
    dispatch_sync(gpuQueue(), ^{
        resumeAt = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        if (eaglContext && allowed) {
            ScopedEAGL current(eaglContext);
            if (current.active) {
                trim(true);
                if (context)
                    context->freeGpuResources();
                glFlush();
            }
        }
    });
}

static sk_sp<SkImage> paintOnGpu(int width, int height, size_t budget, SkImage* previous, void* previousSurface,
    void (*draw)(SkCanvas&, SkImage*, void*), void* job, void** contents, bool* empty, bool* opaque)
{
    size_t surfaceBudget = 0, scratchBudget = 0;
    glesBudgets(budget, &surfaceBudget, &scratchBudget);
    GrSurfaceCharacterization characterization;
    auto* target = &characterization;
    sk_sp<SkImage> prior = sk_ref_sp(previous);
    auto* priorImage = &prior;
    CVOpenGLESTextureRef prevTex = nullptr;
    auto* prevTexPtr = &prevTex;

    dispatch_sync(gpuQueue(), ^{
        NSAutoreleasePool* pool = [[NSAutoreleasePool alloc] init];
        if (prepare(surfaceBudget, scratchBudget)) {
            ScopedEAGL current(eaglContext);
            if (current.active) {
                *target = format.createResized(width, height);
                if (previousSurface) {
                    SurfaceSlot* prevSlot = findByIOSurface(previousSurface);
                    priorImage->reset();
                    if (prevSlot && prevSlot->width == width && prevSlot->height == height) {
                        GrBackendTexture backend;
                        *prevTexPtr = bindTexture(*prevSlot, &backend);
                        if (*prevTexPtr) {
                            auto promise = GrPromiseImageTexture::Make(backend);
                            if (promise) {
                                *priorImage = SkImages::PromiseTextureFrom(context->threadSafeProxy(), backend.getBackendFormat(),
                                    { width, height }, skgpu::Mipmapped::kNo, kTopLeft_GrSurfaceOrigin, kRGBA_8888_SkColorType,
                                    kPremul_SkAlphaType, nullptr,
                                    [](void* value) { return sk_ref_sp(static_cast<GrPromiseImageTexture*>(value)); },
                                    [](void* value) { static_cast<GrPromiseImageTexture*>(value)->unref(); }, promise.release());
                            }
                            if (!*priorImage) {
                                CFRelease(*prevTexPtr);
                                *prevTexPtr = nullptr;
                            }
                        }
                    }
                }
            }
        }
        [pool release];
    });

    if (!characterization.isValid() || (previous && !prior)) {
        if (prevTex) {
            dispatch_sync(gpuQueue(), ^{
                ScopedEAGL current(eaglContext);
                priorImage->reset();
                CFRelease(*prevTexPtr);
                *prevTexPtr = nullptr;
                if (textureCache)
                    CVOpenGLESTextureCacheFlush(textureCache, 0);
            });
        }
        return nullptr;
    }

    GrDeferredDisplayListRecorder recorder(characterization);
    auto canvas = recorder.getCanvas();
    if (!canvas) {
        if (prevTex) {
            dispatch_sync(gpuQueue(), ^{
                ScopedEAGL current(eaglContext);
                priorImage->reset();
                CFRelease(*prevTexPtr);
                *prevTexPtr = nullptr;
            });
        }
        return nullptr;
    }
    draw(*canvas, prior.get(), job);
    auto ddl = recorder.detach();
    if (!ddl) {
        if (prevTex) {
            dispatch_sync(gpuQueue(), ^{
                ScopedEAGL current(eaglContext);
                priorImage->reset();
                CFRelease(*prevTexPtr);
                *prevTexPtr = nullptr;
            });
        }
        return nullptr;
    }

    sk_sp<SkImage> image;
    auto* output = &image;
    auto* recorded = &ddl;

    dispatch_sync(gpuQueue(), ^{
        NSAutoreleasePool* pool = [[NSAutoreleasePool alloc] init];
        ScopedEAGL current(eaglContext);
        // release DDL, promise image and transient GL texture on this serial queue while the GL context is current
        ScopeExit release { [priorImage, recorded, prevTexPtr, pool] {
            priorImage->reset();
            recorded->reset();
            if (*prevTexPtr) {
                CFRelease(*prevTexPtr);
                *prevTexPtr = nullptr;
            }
            if (textureCache)
                CVOpenGLESTextureCacheFlush(textureCache, 0);
            [pool release];
        } };
        if (!allowed || !current.active || !context || std::chrono::steady_clock::now() < resumeAt)
            return;
        SurfaceSlot* slot = acquire(width, height, surfaceBudget, previousSurface);
        if (!slot)
            return;
        GrBackendTexture backend;
        CVOpenGLESTextureRef cvTex = bindTexture(*slot, &backend);
        if (!cvTex)
            return;
        ScopeExit releaseDrawTex { [cvTex] { CFRelease(cvTex); } };
        auto surface = SkSurfaces::WrapBackendTexture(context.get(), backend, kTopLeft_GrSurfaceOrigin, 1,
            kRGBA_8888_SkColorType, nullptr, nullptr);
        if (!surface || !skgpu::ganesh::DrawDDL(surface.get(), *recorded))
            return;
        context->flush();
        if (!context->submit(GrSyncCpu::kYes) || context->abandoned())
            return;
        glFinish();
        surface.reset();
        if (!scanAlpha(slot->pixelBuffer, width, height, empty, opaque))
            return;
        auto info = SkImageInfo::Make(width, height, kBGRA_8888_SkColorType, kPremul_SkAlphaType);
        *output = SkImages::DeferredFromGenerator(std::make_unique<SurfaceImage>(info, slot->pixelBuffer));
        if (*output)
            *contents = slot->ioSurface;
    });
    return image;
}

sk_sp<SkImage> yozora_gles_tile(int width, int height, size_t budget, SkImage* previous, void* previousSurface,
    void (*draw)(SkCanvas&, SkImage*, void*), void* job, void** contents, bool* empty, bool* opaque)
{
    if (!allowed || width <= 0 || height <= 0)
        return nullptr;
    // hybrid CPU+GPU scheduling: if the GPU is already busy on the other raster thread,
    // let this thread rasterize on CPU in parallel instead of waiting idle on gpuQueue()
    if (gpuBusy.exchange(true, std::memory_order_acquire)) {
        ++fallenTiles;
        return nullptr;
    }
    ScopeExit clearBusy { [] { gpuBusy.store(false, std::memory_order_release); } };
    auto image = paintOnGpu(width, height, budget, previous, previousSurface, draw, job, contents, empty, opaque);
    ++(image ? paintedTiles : fallenTiles);
    return image;
}

void yozora_gles_info_read(yozora_gles_info* info)
{
    if (!info)
        return;
    info->state = allowed ? readyState.load() : 0;
    info->tiles = paintedTiles.load();
    info->fallbacks = fallenTiles.load();
    info->surface_bytes = heldBytes.load();
}
