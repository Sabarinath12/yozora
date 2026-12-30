#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <vector>

#include "include/core/SkCanvas.h"
#include "include/core/SkColor.h"
#include "include/core/SkImage.h"
#include "include/core/SkPaint.h"
#include "include/core/SkPath.h"
#include "include/core/SkPathBuilder.h"
#include "include/core/SkPicture.h"
#include "include/core/SkPictureRecorder.h"
#include "include/core/SkRRect.h"
#include "include/core/SkSurface.h"
#include "include/effects/SkGradient.h"
#include "include/gpu/ganesh/GrBackendSurface.h"
#include "include/gpu/ganesh/GrDirectContext.h"
#include "include/gpu/ganesh/SkSurfaceGanesh.h"
#include "include/gpu/ganesh/gl/GrGLAssembleInterface.h"
#include "include/gpu/ganesh/gl/GrGLBackendSurface.h"
#include "include/gpu/ganesh/gl/GrGLDirectContext.h"
#include "include/gpu/ganesh/gl/GrGLInterface.h"
#include "include/gpu/ganesh/gl/GrGLTypes.h"
#include "include/private/chromium/GrDeferredDisplayListRecorder.h"

#ifndef GR_GL_BGRA8
#define GR_GL_BGRA8 0x93A1
#endif
#ifndef GR_GL_RGBA8
#define GR_GL_RGBA8 0x8058
#endif

static double residentMB()
{
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS)
        return -1.0;
    return static_cast<double>(info.resident_size) / (1024.0 * 1024.0);
}

static sk_sp<SkPicture> makeBrowserTilePicture(int width, int height)
{
    SkPictureRecorder rec;
    SkCanvas* c = rec.beginRecording(SkRect::MakeWH(width, height));

    // Background linear gradient (common on YouTube/modern UIs)
    SkPoint pts[2] = { { 0, 0 }, { 0, static_cast<SkScalar>(height) } };
    SkColor4f colors[2] = { SkColor4f::FromColor(SkColorSetARGB(255, 24, 24, 28)), SkColor4f::FromColor(SkColorSetARGB(255, 14, 14, 18)) };
    SkPaint bg;
    bg.setShader(SkShaders::LinearGradient(pts, { { colors, {}, SkTileMode::kClamp }, {} }));
    c->drawRect(SkRect::MakeWH(width, height), bg);

    // Rounded thumbnail card + translucent overlay badges + vector play icon
    for (int i = 0; i < 2; ++i) {
        float x = 8.0f + i * 124.0f;
        SkPaint shadow;
        shadow.setAntiAlias(true);
        shadow.setColor(SkColorSetARGB(96, 0, 0, 0));
        c->drawRRect(SkRRect::MakeRectXY(SkRect::MakeXYWH(x + 2, 10, 116, 80), 8, 8), shadow);

        SkPoint gpts[2] = { { x, 8 }, { x + 116, 88 } };
        SkColor4f gcol[2] = { SkColor4f::FromColor(SkColorSetARGB(255, 220, 50, 70)), SkColor4f::FromColor(SkColorSetARGB(255, 50, 90, 210)) };
        SkPaint card;
        card.setAntiAlias(true);
        card.setShader(SkShaders::LinearGradient(gpts, { { gcol, {}, SkTileMode::kClamp }, {} }));
        c->drawRRect(SkRRect::MakeRectXY(SkRect::MakeXYWH(x, 8, 116, 80), 8, 8), card);

        SkPaint pill;
        pill.setAntiAlias(true);
        pill.setColor(SkColorSetARGB(190, 0, 0, 0));
        c->drawRRect(SkRRect::MakeRectXY(SkRect::MakeXYWH(x + 74, 68, 36, 14), 4, 4), pill);

        SkPaint avatar;
        avatar.setAntiAlias(true);
        avatar.setColor(SkColorSetARGB(255, 90, 190, 250));
        c->drawCircle(x + 14, 106, 11, avatar);

        SkPaint line;
        line.setAntiAlias(true);
        line.setColor(SkColorSetARGB(230, 240, 240, 245));
        c->drawRRect(SkRRect::MakeRectXY(SkRect::MakeXYWH(x + 32, 97, 80, 7), 3, 3), line);
        line.setColor(SkColorSetARGB(140, 180, 180, 190));
        c->drawRRect(SkRRect::MakeRectXY(SkRect::MakeXYWH(x + 32, 109, 54, 6), 3, 3), line);

        SkPathBuilder pb;
        pb.moveTo(x + 52, 38);
        pb.lineTo(x + 52, 58);
        pb.lineTo(x + 69, 48);
        pb.close();
        SkPaint tri;
        tri.setAntiAlias(true);
        tri.setColor(SkColorSetARGB(220, 255, 255, 255));
        c->drawPath(pb.detach(), tri);
    }
    return rec.finishRecordingAsPicture();
}

int main()
{
    @autoreleasepool {
        std::printf("=== Yozora OpenGL ES 2.0 + IOSurface Skia Ganesh Probe ===\n");
        std::printf("Initial resident RAM: %.2f MiB\n", residentMB());

        EAGLContext* eagl = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
        if (!eagl || ![EAGLContext setCurrentContext:eagl]) {
            std::printf("FAIL: EAGLContext(ES2) creation or setCurrentContext failed\n");
            return 1;
        }
        std::printf("GL_VENDOR:   %s\n", reinterpret_cast<const char*>(glGetString(GL_VENDOR)));
        std::printf("GL_RENDERER: %s\n", reinterpret_cast<const char*>(glGetString(GL_RENDERER)));
        std::printf("GL_VERSION:  %s\n", reinterpret_cast<const char*>(glGetString(GL_VERSION)));
        const char* exts = reinterpret_cast<const char*>(glGetString(GL_EXTENSIONS));
        const char* checkExts[] = {
            "GL_APPLE_texture_format_BGRA8888",
            "GL_EXT_texture_format_BGRA8888",
            "GL_OES_rgb8_rgba8",
            "GL_EXT_discard_framebuffer",
            "GL_OES_vertex_array_object",
            "GL_APPLE_framebuffer_multisample",
            "GL_EXT_texture_storage",
            "GL_OES_mapbuffer",
            "GL_EXT_map_buffer_range",
        };
        for (const char* name : checkExts)
            std::printf("  ext %-36s: %s\n", name, (exts && std::strstr(exts, name)) ? "YES" : "no");

        void* glesLib = dlopen("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_LAZY);
        auto interface = GrGLMakeAssembledGLESInterface(glesLib, [](void* ctx, const char* name) -> GrGLFuncPtr {
            void* sym = ctx ? dlsym(ctx, name) : nullptr;
            if (!sym)
                sym = dlsym(RTLD_DEFAULT, name);
            return reinterpret_cast<GrGLFuncPtr>(sym);
        });
        if (!interface) {
            std::printf("FAIL: GrGLMakeAssembledGLESInterface returned null\n");
            return 2;
        }
        std::printf("PASS: GrGLInterface assembled and validated\n");

        GrContextOptions opts;
        opts.fShaderCacheStrategy = GrContextOptions::ShaderCacheStrategy::kBackendSource;
        auto context = GrDirectContexts::MakeGL(interface, opts);
        if (!context) {
            std::printf("FAIL: GrDirectContexts::MakeGL returned null\n");
            return 3;
        }
        context->setResourceCacheLimit(8 * 1024 * 1024);
        std::printf("PASS: GrDirectContext created (RAM now %.2f MiB)\n", residentMB());

        // Check CVPixelBufferGetIOSurface & IOSurfaceIsInUse symbols
        using GetIOSurfaceFn = void* (*)(CVPixelBufferRef);
        using IOSurfaceIsInUseFn = Boolean (*)(void*);
        auto getIOSurface = reinterpret_cast<GetIOSurfaceFn>(dlsym(RTLD_DEFAULT, "CVPixelBufferGetIOSurface"));
        void* ioLib = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
        auto isInUse = ioLib ? reinterpret_cast<IOSurfaceIsInUseFn>(dlsym(ioLib, "IOSurfaceIsInUse")) : nullptr;
        std::printf("CVPixelBufferGetIOSurface symbol: %s, IOSurfaceIsInUse: %s\n",
            getIOSurface ? "FOUND" : "missing", isInUse ? "FOUND" : "missing");
        auto logRef = [&](const char* step, CVPixelBufferRef buf, void* surf) {
            std::printf("  [ref %-24s] bufRC=%ld surfRC=%ld inUse=%d\n", step,
                buf ? static_cast<long>(CFGetRetainCount(buf)) : -1L,
                surf ? static_cast<long>(CFGetRetainCount(static_cast<CFTypeRef>(surf))) : -1L,
                (surf && isInUse) ? (isInUse(surf) ? 1 : 0) : -1);
        };

        CVOpenGLESTextureCacheRef texCache = nullptr;
        CVReturn cvr = CVOpenGLESTextureCacheCreate(kCFAllocatorDefault, nullptr, eagl, nullptr, &texCache);
        if (cvr != kCVReturnSuccess || !texCache) {
            std::printf("FAIL: CVOpenGLESTextureCacheCreate returned %d\n", static_cast<int>(cvr));
            return 4;
        }

        const int W = 256, H = 128;
        NSDictionary* attrs = @{
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferOpenGLESCompatibilityKey: @YES,
        };
        CVPixelBufferRef pb = nullptr;
        cvr = CVPixelBufferCreate(kCFAllocatorDefault, W, H, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &pb);
        if (cvr != kCVReturnSuccess || !pb) {
            std::printf("FAIL: CVPixelBufferCreate returned %d\n", static_cast<int>(cvr));
            return 5;
        }
        void* ioSurface = getIOSurface ? getIOSurface(pb) : nullptr;
        std::printf("PASS: CVPixelBuffer created, IOSurfaceRef=%p, rowBytes=%zu\n", ioSurface, CVPixelBufferGetBytesPerRow(pb));
        logRef("A: after Create", pb, ioSurface);

        CVOpenGLESTextureRef cvTex = nullptr;
        cvr = CVOpenGLESTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache, pb, nullptr,
            GL_TEXTURE_2D, GL_RGBA, W, H, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0, &cvTex);
        if (cvr != kCVReturnSuccess || !cvTex) {
            std::printf("FAIL: CVOpenGLESTextureCacheCreateTextureFromImage returned %d\n", static_cast<int>(cvr));
            return 6;
        }
        GLuint texID = CVOpenGLESTextureGetName(cvTex);
        std::printf("PASS: CVOpenGLESTexture bound to GL_TEXTURE_2D id=%u\n", texID);
        logRef("B: after CreateTexture", pb, ioSurface);

        // Try GR_GL_BGRA8 first, fallback to GR_GL_RGBA8
        GrGLenum chosenFormat = 0;
        SkColorType chosenColorType = kBGRA_8888_SkColorType;
        sk_sp<SkSurface> surface;
        GrGLenum candidates[] = { GR_GL_BGRA8, GR_GL_RGBA8 };
        for (GrGLenum fmt : candidates) {
            GrGLTextureInfo glInfo;
            glInfo.fTarget = GL_TEXTURE_2D;
            glInfo.fID = texID;
            glInfo.fFormat = fmt;
            auto backend = GrBackendTextures::MakeGL(W, H, skgpu::Mipmapped::kNo, glInfo);
            surface = SkSurfaces::WrapBackendTexture(context.get(), backend, kTopLeft_GrSurfaceOrigin, 1,
                kBGRA_8888_SkColorType, nullptr, nullptr);
            std::printf("  WrapBackendTexture(fmt=0x%x, kBGRA_8888): %s\n", fmt, surface ? "SUCCESS" : "null");
            if (surface) {
                chosenFormat = fmt;
                break;
            }
        }
        if (!surface) {
            // Also try kRGBA_8888_SkColorType with GR_GL_RGBA8
            GrGLTextureInfo glInfo { GL_TEXTURE_2D, texID, GR_GL_RGBA8 };
            auto backend = GrBackendTextures::MakeGL(W, H, skgpu::Mipmapped::kNo, glInfo);
            surface = SkSurfaces::WrapBackendTexture(context.get(), backend, kTopLeft_GrSurfaceOrigin, 1,
                kRGBA_8888_SkColorType, nullptr, nullptr);
            std::printf("  WrapBackendTexture(fmt=0x%x, kRGBA_8888): %s\n", GR_GL_RGBA8, surface ? "SUCCESS" : "null");
            if (surface) {
                chosenFormat = GR_GL_RGBA8;
                chosenColorType = kRGBA_8888_SkColorType;
            }
        }
        if (!surface) {
            std::printf("FAIL: Could not wrap CVOpenGLESTexture in SkSurface\n");
            return 7;
        }

        GrSurfaceCharacterization charz;
        bool hasCharz = surface->characterize(&charz);
        std::printf("PASS: surface->characterize(&charz) = %s\n", hasCharz ? "YES" : "NO");

        // Correctness test: 4 quadrants via DDL (or direct canvas if charz fails)
        auto drawQuadrants = [W, H](SkCanvas* canvas) {
            canvas->clear(SK_ColorTRANSPARENT);
            SkPaint p;
            p.setColor(SkColorSetARGB(255, 255, 0, 0)); // Red -> top-left
            canvas->drawRect(SkRect::MakeXYWH(0, 0, W / 2, H / 2), p);
            p.setColor(SkColorSetARGB(255, 0, 255, 0)); // Green -> top-right
            canvas->drawRect(SkRect::MakeXYWH(W / 2, 0, W / 2, H / 2), p);
            p.setColor(SkColorSetARGB(255, 0, 0, 255)); // Blue -> bottom-left
            canvas->drawRect(SkRect::MakeXYWH(0, H / 2, W / 2, H / 2), p);
            p.setColor(SkColorSetARGB(128, 255, 255, 0)); // Translucent yellow -> bottom-right
            canvas->drawRect(SkRect::MakeXYWH(W / 2, H / 2, W / 2, H / 2), p);
        };
        if (hasCharz) {
            GrDeferredDisplayListRecorder rec(charz);
            drawQuadrants(rec.getCanvas());
            auto ddl = rec.detach();
            if (!ddl || !skgpu::ganesh::DrawDDL(surface.get(), ddl)) {
                std::printf("FAIL: DrawDDL failed\n");
                return 8;
            }
        } else {
            drawQuadrants(surface->getCanvas());
        }
        context->flushAndSubmit(GrSyncCpu::kYes);
        glFinish();

        CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        const uint8_t* base = static_cast<const uint8_t*>(CVPixelBufferGetBaseAddress(pb));
        size_t stride = CVPixelBufferGetBytesPerRow(pb);
        auto dumpPixel = [&](const char* label, int x, int y) {
            const uint8_t* px = base + y * stride + x * 4;
            std::printf("  %-14s (%3d,%3d) raw BGRA bytes = [%3u, %3u, %3u, %3u]\n", label, x, y, px[0], px[1], px[2], px[3]);
        };
        std::printf("Pixel verification (expected TL=red [0,0,255,255], TR=green [0,255,0,255], BL=blue [255,0,0,255]):\n");
        dumpPixel("top-left", 16, 16);
        dumpPixel("top-right", W - 16, 16);
        dumpPixel("bottom-left", 16, H - 16);
        dumpPixel("bottom-right", W - 16, H - 16);
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);

        // Head-to-head benchmark: 50 tiles GPU vs CPU
        auto picture = makeBrowserTilePicture(W, H);
        using Clock = std::chrono::steady_clock;

        // Warmup tile 1 (includes shader compilation)
        auto t0 = Clock::now();
        {
            if (hasCharz) {
                GrDeferredDisplayListRecorder rec(charz);
                rec.getCanvas()->clear(SK_ColorTRANSPARENT);
                rec.getCanvas()->drawPicture(picture);
                auto ddl = rec.detach();
                skgpu::ganesh::DrawDDL(surface.get(), ddl);
            } else {
                surface->getCanvas()->clear(SK_ColorTRANSPARENT);
                surface->getCanvas()->drawPicture(picture);
            }
            context->flushAndSubmit(GrSyncCpu::kYes);
            glFinish();
        }
        double gpuWarmupMs = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();

        const int N = 50;
        auto tGpu = Clock::now();
        for (int i = 0; i < N; ++i) {
            if (hasCharz) {
                GrDeferredDisplayListRecorder rec(charz);
                rec.getCanvas()->clear(SK_ColorTRANSPARENT);
                rec.getCanvas()->drawPicture(picture);
                auto ddl = rec.detach();
                skgpu::ganesh::DrawDDL(surface.get(), ddl);
            } else {
                surface->getCanvas()->clear(SK_ColorTRANSPARENT);
                surface->getCanvas()->drawPicture(picture);
            }
            context->flushAndSubmit(GrSyncCpu::kYes);
            glFinish();
        }
        double gpuTotalMs = std::chrono::duration<double, std::milli>(Clock::now() - tGpu).count();

        // CPU SkSurfaces::Raster benchmark on identical picture
        auto cpuSurface = SkSurfaces::Raster(SkImageInfo::Make(W, H, kBGRA_8888_SkColorType, kPremul_SkAlphaType));
        auto tCpu = Clock::now();
        for (int i = 0; i < N; ++i) {
            cpuSurface->getCanvas()->clear(SK_ColorTRANSPARENT);
            cpuSurface->getCanvas()->drawPicture(picture);
            auto img = cpuSurface->makeImageSnapshot();
            (void)img;
        }
        double cpuTotalMs = std::chrono::duration<double, std::milli>(Clock::now() - tCpu).count();

        std::printf("\n=== Benchmark Results (50 x 256x128 browser-card tiles) ===\n");
        std::printf("  Chosen format: 0x%x, colorType=%d, DDL=%s\n", chosenFormat, static_cast<int>(chosenColorType), hasCharz ? "YES" : "NO");
        std::printf("  GPU tile #1 (shader compile warmup): %.2f ms\n", gpuWarmupMs);
        std::printf("  GPU steady-state: %.2f ms total (%.2f ms/tile)\n", gpuTotalMs, gpuTotalMs / N);
        std::printf("  CPU raster:       %.2f ms total (%.2f ms/tile)\n", cpuTotalMs, cpuTotalMs / N);
        std::printf("  Speedup (CPU/GPU): %.2fx\n", cpuTotalMs / gpuTotalMs);
        std::printf("  Final resident RAM: %.2f MiB\n", residentMB());

        logRef("C: after DrawDDL+Finish", pb, ioSurface);
        surface.reset();
        CFRelease(cvTex);
        CVOpenGLESTextureCacheFlush(texCache, 0);
        logRef("D: reset+CFRelease+Flush", pb, ioSurface);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glBindTexture(GL_TEXTURE_2D, 0);
        glFinish();
        CVOpenGLESTextureCacheFlush(texCache, 0);
        logRef("E: unbind+Finish+Flush", pb, ioSurface);
        context->flushAndSubmit(GrSyncCpu::kYes);
        context->performDeferredCleanup(std::chrono::milliseconds(0));
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glBindTexture(GL_TEXTURE_2D, 0);
        glFinish();
        CVOpenGLESTextureCacheFlush(texCache, 0);
        logRef("F: deferredCleanup+Flush", pb, ioSurface);
        context->freeGpuResources();
        glFinish();
        CVOpenGLESTextureCacheFlush(texCache, 0);
        logRef("G: freeGpuRes+Flush", pb, ioSurface);
        context.reset();
        CFRelease(texCache);
        logRef("H: after release texCache", pb, ioSurface);
        CVPixelBufferRelease(pb);
        [EAGLContext setCurrentContext:nil];
        [eagl release];
        if (glesLib)
            dlclose(glesLib);
        std::printf("ALL PROBE CHECKS COMPLETE!\n");
        return 0;
    }
}
