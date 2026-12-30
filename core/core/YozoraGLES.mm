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
#include <pthread.h>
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

// dedicated serial worker thread so EAGLContext stays bound across tiles without per-tile
// setCurrentContext churn, and unbinds cleanly on backgrounding
class GlesWorker {
public:
    void runSync(std::function<void()> task)
    {
        pthread_mutex_lock(&m_lock);
        ensureStarted();
        while (m_hasTask)
            pthread_cond_wait(&m_done, &m_lock);
        m_task = std::move(task);
        m_hasTask = true;
        pthread_cond_signal(&m_wake);
        while (m_hasTask)
            pthread_cond_wait(&m_done, &m_lock);
        pthread_mutex_unlock(&m_lock);
    }

    void runSyncIfStarted(std::function<void()> task)
    {
        pthread_mutex_lock(&m_lock);
        if (!m_started) {
            pthread_mutex_unlock(&m_lock);
            return;
        }
        while (m_hasTask)
            pthread_cond_wait(&m_done, &m_lock);
        m_task = std::move(task);
        m_hasTask = true;
        pthread_cond_signal(&m_wake);
        while (m_hasTask)
            pthread_cond_wait(&m_done, &m_lock);
        pthread_mutex_unlock(&m_lock);
    }

private:
    void ensureStarted()
    {
        if (m_started)
            return;
        pthread_t thread;
        if (pthread_create(&thread, nullptr, &GlesWorker::entry, this) == 0) {
            pthread_detach(thread);
            m_started = true;
        }
    }

    static void* entry(void* arg)
    {
        pthread_setname_np("yozora.gles");
        auto* self = static_cast<GlesWorker*>(arg);
        for (;;) {
            pthread_mutex_lock(&self->m_lock);
            while (!self->m_hasTask)
                pthread_cond_wait(&self->m_wake, &self->m_lock);
            auto fn = std::move(self->m_task);
            pthread_mutex_unlock(&self->m_lock);

            NSAutoreleasePool* pool = [[NSAutoreleasePool alloc] init];
            if (fn)
                fn();
            [pool release];

            pthread_mutex_lock(&self->m_lock);
            self->m_hasTask = false;
            pthread_cond_broadcast(&self->m_done);
            pthread_mutex_unlock(&self->m_lock);
        }
        return nullptr;
    }

    pthread_mutex_t m_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t m_wake = PTHREAD_COND_INITIALIZER;
    pthread_cond_t m_done = PTHREAD_COND_INITIALIZER;
    std::function<void()> m_task;
    bool m_started { false };
    bool m_hasTask { false };
};

GlesWorker& worker()
{
    static GlesWorker* instance = new GlesWorker;
    return *instance;
}

using GetIOSurfaceFn = void* (*)(CVPixelBufferRef);
using IOSurfaceGetUseCountFn = int32_t (*)(void*);

// pooled IOSurface-backed CVPixelBuffer with its cached GL_TEXTURE_2D handle so tile reuse
// avoids per-tile CoreVideo texture creation and cache flushes
struct SurfaceSlot {
    CVPixelBufferRef pixelBuffer { nullptr };
    CVOpenGLESTextureRef texture { nullptr };
    void* ioSurface { nullptr };
    GLuint texID { 0 };
    int width { 0 };
    int height { 0 };
    size_t bytes { 0 };
    CFIndex baseBufferRetainCount { 1 };
    CFIndex baseSurfaceRetainCount { 1 };
    int32_t baseUseCount { 1 };
};

std::atomic<bool> allowed { false };
// hybrid CPU+GPU concurrency: while one raster thread drives SGX543, a sibling raster thread
// paints its tile on CPU in parallel instead of waiting idle on the GL worker
std::atomic<bool> gpuBusy { false };
std::atomic<bool> formatReady { false };
std::atomic<unsigned long long> paintedTiles { 0 };
std::atomic<unsigned long long> fallenTiles { 0 };
std::atomic<int> readyState { 3 };
std::atomic<unsigned long long> heldBytes { 0 };

// touched only on yozora.gles (except immutable `format` read after `formatReady` release)
EAGLContext* eaglContext { nil };
bool contextBound { false };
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

bool ensureBound()
{
    if (!eaglContext)
        return false;
    if (contextBound)
        return true;
    contextBound = [EAGLContext setCurrentContext:eaglContext] != NO;
    return contextBound;
}

void unbindContext(bool finishFirst)
{
    if (!contextBound)
        return;
    if (finishFirst)
        glFinish();
    [EAGLContext setCurrentContext:nil];
    contextBound = false;
}

void releaseSlot(SurfaceSlot& slot)
{
    if (slot.texture) {
        CFRelease(slot.texture);
        slot.texture = nullptr;
    }
    if (slot.pixelBuffer) {
        CVPixelBufferRelease(slot.pixelBuffer);
        slot.pixelBuffer = nullptr;
    }
    slot.ioSurface = nullptr;
    slot.texID = 0;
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
    if (textureCache)
        CVOpenGLESTextureCacheFlush(textureCache, 0);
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

GrBackendTexture backendTextureFor(const SurfaceSlot& slot)
{
    GrGLTextureInfo info;
    info.fTarget = GL_TEXTURE_2D;
    info.fID = slot.texID;
    info.fFormat = GR_GL_RGBA8;
    return GrBackendTextures::MakeGL(slot.width, slot.height, skgpu::Mipmapped::kNo, info);
}

SurfaceSlot* acquire(int width, int height, size_t budget, void* excludeSurface)
{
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

    CVOpenGLESTextureRef cvTex = nullptr;
    if (!textureCache || CVOpenGLESTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pb, nullptr,
            GL_TEXTURE_2D, GL_RGBA, width, height, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0, &cvTex) != kCVReturnSuccess || !cvTex) {
        CVPixelBufferRelease(pb);
        return nullptr;
    }

    GLuint texID = CVOpenGLESTextureGetName(cvTex);
    glBindTexture(GL_TEXTURE_2D, texID);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glBindTexture(GL_TEXTURE_2D, 0);
    if (context)
        context->resetContext(kTextureBinding_GrGLBackendState);

    SurfaceSlot slot;
    slot.pixelBuffer = pb;
    slot.texture = cvTex;
    slot.ioSurface = ioSurface;
    slot.texID = texID;
    slot.width = width;
    slot.height = height;
    slot.bytes = actualBytes;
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
        return ensureBound();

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
    if (eaglContext && ensureBound()) {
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
                auto backend = backendTextureFor(*slot);
                auto surface = SkSurfaces::WrapBackendTexture(context.get(), backend, kTopLeft_GrSurfaceOrigin, 1,
                    kRGBA_8888_SkColorType, nullptr, nullptr);
                if (surface) {
                    step = "surface characterization";
                    bool ok = surface->characterize(&format);
                    surface.reset();
                    // release the 16x16 probe slot right away
                    trim(false);
                    if (ok) {
                        formatReady.store(true, std::memory_order_release);
                        readyState = 1;
                        const char* renderer = reinterpret_cast<const char*>(glGetString(GL_RENDERER));
                        yozora_log(YOZORA_LOG_INFO, "raster", "OpenGL ES tiles ready on %s (surface %zu, scratch %zu)",
                            renderer ? renderer : "unknown", budget, scratch);
                        return true;
                    }
                }
            }
        }
    }

    if (eaglContext) {
        if (ensureBound()) {
            context.reset();
            trim(false);
            if (textureCache) {
                CFRelease(textureCache);
                textureCache = nullptr;
            }
            unbindContext(false);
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
        *surfaceBudget = std::min(*surfaceBudget, static_cast<size_t>(10 * 1024 * 1024));
        *scratchBudget = std::min(*scratchBudget, static_cast<size_t>(3 * 1024 * 1024));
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
        // finish all GL work and unbind before backgrounding so iOS never kills the app in GPUSandbox
        worker().runSyncIfStarted([] {
            if (eaglContext)
                unbindContext(true);
        });
    }
}

void yozora_gles_trim()
{
    worker().runSyncIfStarted([] {
        resumeAt = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        if (eaglContext && allowed && ensureBound()) {
            trim(true);
            if (context)
                context->freeGpuResources();
            glFlush();
        }
    });
}

static sk_sp<SkImage> paintOnGpu(int width, int height, size_t budget, SkImage* previous, void* previousSurface,
    void (*draw)(SkCanvas&, SkImage*, void*), void* job, void** contents, bool* empty, bool* opaque)
{
    size_t surfaceBudget = 0, scratchBudget = 0;
    glesBudgets(budget, &surfaceBudget, &scratchBudget);
    GrSurfaceCharacterization characterization;
    sk_sp<SkImage> prior = sk_ref_sp(previous);

    // fast path: once initialized, tiles without partial-damage previousSurface skip the pre-DDL
    // worker hop completely because `format` is immutable
    if (formatReady.load(std::memory_order_acquire) && !previousSurface) {
        characterization = format.createResized(width, height);
    } else {
        worker().runSync([&] {
            if (!prepare(surfaceBudget, scratchBudget))
                return;
            characterization = format.createResized(width, height);
            if (previousSurface) {
                SurfaceSlot* prevSlot = findByIOSurface(previousSurface);
                prior.reset();
                if (prevSlot && prevSlot->width == width && prevSlot->height == height) {
                    auto backend = backendTextureFor(*prevSlot);
                    auto promise = GrPromiseImageTexture::Make(backend);
                    if (promise) {
                        prior = SkImages::PromiseTextureFrom(context->threadSafeProxy(), backend.getBackendFormat(),
                            { width, height }, skgpu::Mipmapped::kNo, kTopLeft_GrSurfaceOrigin, kRGBA_8888_SkColorType,
                            kPremul_SkAlphaType, nullptr,
                            [](void* value) { return sk_ref_sp(static_cast<GrPromiseImageTexture*>(value)); },
                            [](void* value) { static_cast<GrPromiseImageTexture*>(value)->unref(); }, promise.release());
                    }
                }
            }
        });
    }

    if (!characterization.isValid() || (previous && !prior))
        return nullptr;

    GrDeferredDisplayListRecorder recorder(characterization);
    auto canvas = recorder.getCanvas();
    if (!canvas)
        return nullptr;
    draw(*canvas, prior.get(), job);
    auto ddl = recorder.detach();
    if (!ddl)
        return nullptr;

    sk_sp<SkImage> image;
    worker().runSync([&] {
        // release DDL and promise image on the GL thread while context is bound
        ScopeExit release { [&] {
            prior.reset();
            ddl.reset();
        } };
        if (!allowed || !prepare(surfaceBudget, scratchBudget) || !context)
            return;
        SurfaceSlot* slot = acquire(width, height, surfaceBudget, previousSurface);
        if (!slot)
            return;
        auto backend = backendTextureFor(*slot);
        auto surface = SkSurfaces::WrapBackendTexture(context.get(), backend, kTopLeft_GrSurfaceOrigin, 1,
            kRGBA_8888_SkColorType, nullptr, nullptr);
        if (!surface || !skgpu::ganesh::DrawDDL(surface.get(), ddl))
            return;
        context->flush();
        if (!context->submit(GrSyncCpu::kYes) || context->abandoned())
            return;
        glFinish();
        surface.reset();
        if (!scanAlpha(slot->pixelBuffer, width, height, empty, opaque))
            return;
        auto info = SkImageInfo::Make(width, height, kBGRA_8888_SkColorType, kPremul_SkAlphaType);
        image = SkImages::DeferredFromGenerator(std::make_unique<SurfaceImage>(info, slot->pixelBuffer));
        if (image)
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
    // let this thread rasterize on CPU in parallel instead of waiting idle on the GL thread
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
