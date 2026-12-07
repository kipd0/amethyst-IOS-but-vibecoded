/*
 * Amethyst Minecraft 26.3 SDL3/MobileGlues bridge.
 * SDL's UIKit driver uses EAGL; Minecraft's desktop GL backend needs the
 * exact same renderer library and EGL context as LWJGL. Keep the existing
 * SDL3 binary for input, window events and Vulkan. This bridge is installed
 * only for 26.3 MobileGlues launches; legacy GLFW never sees these hooks.
 */
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import "SurfaceViewController.h"
#include <EGL/egl.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "external/fishhook/fishhook.h"

// SDL 3.4 ABI. Do not use GLFW flags here.
#define SDL_WINDOW_OPENGL UINT64_C(0x2)
#define SDL_WINDOW_UTILITY UINT64_C(0x20000)
#define SDL_WINDOW_VULKAN UINT64_C(0x10000000)
#define SDL_GL_CONTEXT_MAJOR_VERSION 17
#define SDL_GL_CONTEXT_MINOR_VERSION 18
#define SDL_GL_SHARE_WITH_CURRENT_CONTEXT 21

#ifndef EGL_CONTEXT_MINOR_VERSION
#define EGL_CONTEXT_MINOR_VERSION 0x30FB
#endif

static void *sdl;
static void *renderer;
static EGLDisplay display = EGL_NO_DISPLAY;
static EGLSurface windowSurface = EGL_NO_SURFACE;
static bool active;
static void *primaryWindow;
static unsigned primaryRefs;
static bool primaryUtility;
static int interval = 1;

// SDL_GLAttr values are stable for the bundled SDL 3.4 runtime.
static const int defaultAttrs[28] = {
    [0] = 8, [1] = 8, [2] = 8, [3] = 8, [5] = 1, [6] = 16,
    [15] = -1, [17] = 3, [18] = 3, [20] = 1, [22] = -1
};
static int attrs[28];
static bool attrSet[28];

typedef struct Context {
    EGLContext context;
    EGLConfig config;
    EGLSurface pbuffer;
    struct Context *next;
} Context;
static Context *contexts;
static __thread Context *current;
static __thread void *currentWindow;

#define EGL_FN(fn) static __typeof__(&fn) p_##fn
EGL_FN(eglGetDisplay);
EGL_FN(eglInitialize);
EGL_FN(eglTerminate);
EGL_FN(eglBindAPI);
EGL_FN(eglChooseConfig);
EGL_FN(eglGetConfigAttrib);
EGL_FN(eglCreateContext);
EGL_FN(eglDestroyContext);
EGL_FN(eglCreateWindowSurface);
EGL_FN(eglCreatePbufferSurface);
EGL_FN(eglDestroySurface);
EGL_FN(eglMakeCurrent);
EGL_FN(eglSwapBuffers);
EGL_FN(eglSwapInterval);
EGL_FN(eglGetError);
EGL_FN(eglGetProcAddress);
#undef EGL_FN

static bool (*realLoad)(const char *);
static void (*realUnload)(void);
static void *(*realGetProc)(const char *);
static void *(*realCreateContext)(void *);
static bool (*realMakeCurrent)(void *, void *);
static bool (*realDestroyContext)(void *);
static bool (*realSwap)(void *);
static bool (*realSetInterval)(int);
static bool (*realGetInterval)(int *);
static void *(*realGetCurrentContext)(void);
static void *(*realGetCurrentWindow)(void);
static bool (*realSetAttribute)(int,int);
static bool (*realGetAttribute)(int,int *);
static void (*realResetAttributes)(void);
static void *(*realCreateWindow)(const char *,int,int,uint64_t);
static void *(*realCreateWindowWithProperties)(uint32_t);
static void (*realDestroyWindow)(void *);
static uint64_t (*realGetWindowFlags)(void *);

static bool fail(const char *message) {
    NSLog(@"[MC263GL] %s", message);
    bool (*setError)(const char *, ...) = sdl ? dlsym(sdl, "SDL_SetError") : NULL;
    if (setError) setError("%s", message);
    return false;
}

static bool eglFail(const char *operation) {
    char msg[160];
    snprintf(msg, sizeof(msg), "%s failed (EGL 0x%x)", operation,
             p_eglGetError ? p_eglGetError() : 0);
    return fail(msg);
}

static void resetDisplayIfUnused(void) {
    if (contexts || display == EGL_NO_DISPLAY) return;
    if (windowSurface != EGL_NO_SURFACE) {
        p_eglDestroySurface(display, windowSurface);
        windowSurface = EGL_NO_SURFACE;
    }
    p_eglTerminate(display);
    display = EGL_NO_DISPLAY;
    active = false;
}

static bool loadLibrary(const char *path) {
    // Never claim a non-MobileGlues provider was loaded.
    if (path && *path) {
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        if (strcmp(base, "libmobileglues.dylib"))
            return realLoad ? realLoad(path) : false;
    }
    if (active) return true;

    NSString *bundled = [NSBundle.mainBundle.bundlePath
        stringByAppendingPathComponent:@"Frameworks/libmobileglues.dylib"];
    // Resolve the exact same image LWJGL opened, without promoting its
    // private glslang/SPIRV symbols into the global namespace.
    if (!renderer) {
        const char *library = (path && path[0] == '/') ? path : bundled.UTF8String;
        renderer = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    }
    if (!renderer) return fail("Could not open MobileGlues");
#define LOAD(fn) do { p_##fn = (__typeof__(p_##fn))dlsym(renderer, #fn); \
    if (!p_##fn) return fail("Missing MobileGlues EGL entry point: " #fn); } while (0)
    LOAD(eglGetDisplay); LOAD(eglInitialize); LOAD(eglTerminate);
    LOAD(eglBindAPI); LOAD(eglChooseConfig); LOAD(eglGetConfigAttrib);
    LOAD(eglCreateContext); LOAD(eglDestroyContext);
    LOAD(eglCreateWindowSurface); LOAD(eglCreatePbufferSurface);
    LOAD(eglDestroySurface); LOAD(eglMakeCurrent); LOAD(eglSwapBuffers);
    LOAD(eglSwapInterval); LOAD(eglGetError); LOAD(eglGetProcAddress);
#undef LOAD

    display = p_eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (display == EGL_NO_DISPLAY) return eglFail("eglGetDisplay");
    if (!p_eglInitialize(display, NULL, NULL)) {
        display = EGL_NO_DISPLAY;
        return eglFail("eglInitialize");
    }
    // MobileGlues 2.0.1 virtualizes desktop OpenGL over the ES backend.
    // Use its own EGL entry points to retain its per-context state tracking.
    if (!p_eglBindAPI(EGL_OPENGL_API)) {
        eglFail("eglBindAPI");
        resetDisplayIfUnused();
        return false;
    }
    active = true;
    NSLog(@"[MC263GL] SDL OpenGL library initialized through MobileGlues EGL");
    return true;
}

static void unloadLibrary(void) {
    if (!active) { if (realUnload) realUnload(); return; }
    resetDisplayIfUnused();
}

static void *getProcAddress(const char *name) {
    if (!active) return realGetProc ? realGetProc(name) : NULL;
    if (!name) return NULL;
    // Match LWJGL 3.4.3 GL's provider chain: EGL resolver, then the same
    // library's exported symbol. RenderPearl compares glGetError pointers.
    void *p = (void *)p_eglGetProcAddress(name);
    if (!p) p = dlsym(renderer, name);
    if (!strcmp(name, "glGetError"))
        NSLog(@"[MC263GL] glGetError provider=%p", p);
    return p;
}

static int getAttr(int index) {
    return attrs[index];
}

static bool setAttribute(int index, int value) {
    bool ok = realSetAttribute ? realSetAttribute(index, value) : false;
    if (ok && index >= 0 && index < 28) {
        attrs[index] = value;
        attrSet[index] = true;
    }
    return ok;
}

static void resetAttributes(void) {
    if (realResetAttributes) realResetAttributes();
    memcpy(attrs, defaultAttrs, sizeof(attrs));
    memset(attrSet, 0, sizeof(attrSet));
}

static Context *findContext(void *ctx) {
    for (Context *c = contexts; c; c = c->next)
        if (c->context == (EGLContext)ctx) return c;
    return NULL;
}

static bool isUtility(void *window) {
    if (window == primaryWindow) return primaryUtility;
    return realGetWindowFlags && (realGetWindowFlags(window) & SDL_WINDOW_UTILITY);
}

static EGLSurface surfaceFor(void *window, Context *ctx) {
    if (!window || isUtility(window)) {
        if (ctx->pbuffer == EGL_NO_SURFACE) {
            const EGLint a[] = { EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE };
            ctx->pbuffer = p_eglCreatePbufferSurface(display, ctx->config, a);
        }
        return ctx->pbuffer;
    }
    if (windowSurface == EGL_NO_SURFACE) {
        // Reuse Amethyst's existing CAMetalLayer instead of creating another
        // UIWindow or using SDL's EAGL drawable. UIKit owns the layer.
        __block CALayer *layer = nil;
        void (^readLayer)(void) = ^{ layer = [SurfaceViewController surface].layer; };
        if (NSThread.isMainThread) readLayer();
        else dispatch_sync(dispatch_get_main_queue(), readLayer);
        if (![layer isKindOfClass:CAMetalLayer.class]) {
            fail("Amethyst Metal game surface unavailable");
            return EGL_NO_SURFACE;
        }
        windowSurface = p_eglCreateWindowSurface(display, ctx->config,
            (__bridge EGLNativeWindowType)layer, NULL);
    }
    return windowSurface;
}

static bool makeCurrent(void *window, void *context) {
    if (!active) return realMakeCurrent ? realMakeCurrent(window, context) : false;
    Context *ctx = findContext(context);
    if (context && !ctx) return fail("Unknown MobileGlues context");
    if (!ctx) {
        if (!p_eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT))
            return eglFail("eglMakeCurrent (release)");
        current = NULL;
        currentWindow = NULL;
        return true;
    }
    EGLSurface surface = surfaceFor(window, ctx);
    if (surface == EGL_NO_SURFACE) return eglFail("eglCreateSurface");
    if (!p_eglMakeCurrent(display, surface, surface, ctx->context))
        return eglFail("eglMakeCurrent");
    current = ctx;
    currentWindow = window;
    return true;
}

static void *createContext(void *window) {
    if (!active) return realCreateContext ? realCreateContext(window) : NULL;
    if (!p_eglBindAPI(EGL_OPENGL_API)) { eglFail("eglBindAPI"); return NULL; }
    const EGLint configAttrs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT | EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
        EGL_RED_SIZE, getAttr(0), EGL_GREEN_SIZE, getAttr(1),
        EGL_BLUE_SIZE, getAttr(2), EGL_ALPHA_SIZE, getAttr(3),
        EGL_DEPTH_SIZE, getAttr(6), EGL_STENCIL_SIZE, getAttr(7),
        EGL_SAMPLE_BUFFERS, getAttr(13), EGL_SAMPLES, getAttr(14), EGL_NONE
    };
    EGLConfig config = NULL;
    EGLint count = 0;
    if (!p_eglChooseConfig(display, configAttrs, &config, 1, &count) || count < 1) {
        eglFail("eglChooseConfig");
        return NULL;
    }
    const EGLint contextAttrs[] = {
        EGL_CONTEXT_CLIENT_VERSION, getAttr(SDL_GL_CONTEXT_MAJOR_VERSION),
        EGL_CONTEXT_MINOR_VERSION, getAttr(SDL_GL_CONTEXT_MINOR_VERSION), EGL_NONE
    };
    EGLContext share = (getAttr(SDL_GL_SHARE_WITH_CURRENT_CONTEXT) && current)
        ? current->context : EGL_NO_CONTEXT;
    Context *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) { fail("Out of memory creating EGL context"); return NULL; }
    ctx->config = config;
    ctx->pbuffer = EGL_NO_SURFACE;
    ctx->context = p_eglCreateContext(display, config, share, contextAttrs);
    if (ctx->context == EGL_NO_CONTEXT) {
        eglFail("eglCreateContext");
        free(ctx);
        return NULL;
    }
    ctx->next = contexts;
    contexts = ctx;
    if (!makeCurrent(window, ctx->context)) {
        contexts = ctx->next;
        if (ctx->pbuffer != EGL_NO_SURFACE) p_eglDestroySurface(display, ctx->pbuffer);
        p_eglDestroyContext(display, ctx->context);
        free(ctx);
        return NULL;
    }
    NSLog(@"[MC263GL] OpenGL context created (%d.%d, utility=%d)",
        getAttr(17), getAttr(18), isUtility(window));
    return ctx->context;
}

static bool destroyContext(void *context) {
    if (!active) return realDestroyContext ? realDestroyContext(context) : false;
    Context **link = &contexts;
    while (*link && (*link)->context != (EGLContext)context) link = &(*link)->next;
    if (!*link) return fail("Unknown MobileGlues context");
    Context *ctx = *link;
    if (current == ctx && !makeCurrent(NULL, NULL)) return false;
    if (!p_eglDestroyContext(display, ctx->context)) return eglFail("eglDestroyContext");
    if (ctx->pbuffer != EGL_NO_SURFACE) p_eglDestroySurface(display, ctx->pbuffer);
    *link = ctx->next;
    free(ctx);
    return true;
}

static bool swapWindow(void *window) {
    if (!active) return realSwap ? realSwap(window) : false;
    if (!current || window != currentWindow) return fail("No current EGL window");
    EGLSurface surface = surfaceFor(window, current);
    if (surface == EGL_NO_SURFACE || !p_eglSwapBuffers(display, surface))
        return eglFail("eglSwapBuffers");
    return true;
}

static bool setInterval(int value) {
    if (!active) return realSetInterval ? realSetInterval(value) : false;
    if (!p_eglSwapInterval(display, value)) return eglFail("eglSwapInterval");
    interval = value;
    return true;
}

static bool getInterval(int *value) {
    if (!active) return realGetInterval ? realGetInterval(value) : false;
    if (!value) return false;
    *value = interval;
    return true;
}

static void *getCurrentContext(void) {
    if (!active) return realGetCurrentContext ? realGetCurrentContext() : NULL;
    return current ? current->context : NULL;
}

static void *getCurrentWindow(void) {
    if (!active) return realGetCurrentWindow ? realGetCurrentWindow() : NULL;
    return currentWindow;
}

static bool getAttribute(int index, int *value) {
    if (!active) return realGetAttribute ? realGetAttribute(index, value) : false;
    if (!value || index < 0 || index >= 28) return false;
    static const EGLint configMap[16] = {
        [0] = EGL_RED_SIZE, [1] = EGL_GREEN_SIZE, [2] = EGL_BLUE_SIZE,
        [3] = EGL_ALPHA_SIZE, [4] = EGL_BUFFER_SIZE, [6] = EGL_DEPTH_SIZE,
        [7] = EGL_STENCIL_SIZE, [13] = EGL_SAMPLE_BUFFERS, [14] = EGL_SAMPLES
    };
    if (current && index < 16 && configMap[index]) {
        EGLint actual = 0;
        if (!p_eglGetConfigAttrib(display, current->config, configMap[index], &actual))
            return eglFail("eglGetConfigAttrib");
        *value = actual;
        return true;
    }
    // Context version, profile and requested SDL attributes. Do not advertise
    // any unavailable optional graphics features just to pass a capability test.
    if (index == 22 && !attrSet[index]) { *value = 0; return true; }
    *value = attrs[index];
    return true;
}

static bool isGLWindow(uint64_t flags) {
    return active && (flags & SDL_WINDOW_OPENGL) && !(flags & SDL_WINDOW_VULKAN);
}

static void *reuseWindow(uint64_t flags) {
    if (!isGLWindow(flags) || !primaryWindow) return NULL;
    // UIKit SDL permits only one native window per display. RenderPearl
    // creates a utility window followed by its real game window.
    if (!primaryUtility && !(flags & SDL_WINDOW_UTILITY)) return NULL;
    primaryRefs++;
    if (!(flags & SDL_WINDOW_UTILITY)) primaryUtility = false;
    NSLog(@"[MC263GL] Reusing SDL host window, refs=%u utility=%d",
        primaryRefs, primaryUtility);
    return primaryWindow;
}

static void noteWindow(void *window, uint64_t flags) {
    if (window && isGLWindow(flags) && !primaryWindow) {
        primaryWindow = window;
        primaryRefs = 1;
        primaryUtility = (flags & SDL_WINDOW_UTILITY) != 0;
    }
}

static void *createWindow(const char *title, int w, int h, uint64_t flags) {
    void *window = reuseWindow(flags);
    if (window) return window;
    window = realCreateWindow ? realCreateWindow(title, w, h, flags) : NULL;
    noteWindow(window, flags);
    return window;
}

static void *createWindowWithProperties(uint32_t props) {
    int64_t (*number)(uint32_t, const char *, int64_t) =
        dlsym(sdl, "SDL_GetNumberProperty");
    bool (*boolean)(uint32_t, const char *, bool) =
        dlsym(sdl, "SDL_GetBooleanProperty");
    uint64_t flags = number ? (uint64_t)number(props, "SDL.window.create.flags", 0) : 0;
    if (boolean) {
        if (boolean(props, "SDL.window.create.opengl", false)) flags |= SDL_WINDOW_OPENGL;
        if (boolean(props, "SDL.window.create.utility", false)) flags |= SDL_WINDOW_UTILITY;
        if (boolean(props, "SDL.window.create.vulkan", false)) flags |= SDL_WINDOW_VULKAN;
    }
    void *window = reuseWindow(flags);
    if (window) return window;
    window = realCreateWindowWithProperties ? realCreateWindowWithProperties(props) : NULL;
    noteWindow(window, flags);
    return window;
}

static void destroyWindow(void *window) {
    if (window && window == primaryWindow) {
        if (primaryRefs > 1) { primaryRefs--; return; }
        primaryWindow = NULL;
        primaryRefs = 0;
        primaryUtility = false;
    }
    if (realDestroyWindow) realDestroyWindow(window);
}

static uint64_t getWindowFlags(void *window) {
    uint64_t flags = realGetWindowFlags ? realGetWindowFlags(window) : 0;
    if (active && window == primaryWindow && !primaryUtility)
        flags &= ~SDL_WINDOW_UTILITY;
    return flags;
}

// Only LWJGL's imports are rebound, not SDL's own functions, not MobileGlues
// and not the rest of the app. Match SDL symbols by their actual image.
static void *bridgeDlsym(void *handle, const char *name) {
    if (!name || strncmp(name, "SDL_", 4))
        __attribute__((musttail)) return dlsym(handle, name);
    void *original = dlsym(handle, name);
    Dl_info info;
    if (!original || !dladdr(original, &info) || !info.dli_fname ||
        !strstr(info.dli_fname, "/MC263/libSDL3")) return original;
#define HOOK(symbol, saved, replacement) \
    if (!strcmp(name, symbol)) { saved = (__typeof__(saved))original; return (void *)replacement; }
    HOOK("SDL_GL_LoadLibrary", realLoad, loadLibrary);
    HOOK("SDL_GL_UnloadLibrary", realUnload, unloadLibrary);
    HOOK("SDL_GL_GetProcAddress", realGetProc, getProcAddress);
    HOOK("SDL_GL_CreateContext", realCreateContext, createContext);
    HOOK("SDL_GL_MakeCurrent", realMakeCurrent, makeCurrent);
    HOOK("SDL_GL_DestroyContext", realDestroyContext, destroyContext);
    HOOK("SDL_GL_SwapWindow", realSwap, swapWindow);
    HOOK("SDL_GL_SetSwapInterval", realSetInterval, setInterval);
    HOOK("SDL_GL_GetSwapInterval", realGetInterval, getInterval);
    HOOK("SDL_GL_GetCurrentContext", realGetCurrentContext, getCurrentContext);
    HOOK("SDL_GL_GetCurrentWindow", realGetCurrentWindow, getCurrentWindow);
    HOOK("SDL_GL_SetAttribute", realSetAttribute, setAttribute);
    HOOK("SDL_GL_GetAttribute", realGetAttribute, getAttribute);
    HOOK("SDL_GL_ResetAttributes", realResetAttributes, resetAttributes);
    HOOK("SDL_CreateWindow", realCreateWindow, createWindow);
    HOOK("SDL_CreateWindowWithProperties", realCreateWindowWithProperties, createWindowWithProperties);
    HOOK("SDL_DestroyWindow", realDestroyWindow, destroyWindow);
    HOOK("SDL_GetWindowFlags", realGetWindowFlags, getWindowFlags);
#undef HOOK
    return original;
}

static void lwjglImageAdded(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "/MC263/liblwjgl.dylib")) return;
    struct rebinding binding = { "dlsym", (void *)bridgeDlsym, NULL };
    rebind_symbols_image((void *)header, slide, &binding, 1);
}

void AASDL_InstallMobileGluesHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSBundle.mainBundle.bundlePath
            stringByAppendingPathComponent:@"Frameworks/MC263/libSDL3.dylib"];
        sdl = dlopen(path.UTF8String, RTLD_LAZY | RTLD_NOLOAD);
        if (!sdl) {
            NSLog(@"[MC263GL] SDL3 handle unavailable; keeping existing renderer path");
            return;
        }
        resetAttributes();
        // Resolve original flags before any window is created. LWJGL
        // initializes the remaining function table via dlsym later.
        realGetWindowFlags = dlsym(sdl, "SDL_GetWindowFlags");
        _dyld_register_func_for_add_image(lwjglImageAdded);
        NSLog(@"[MC263GL] Installed experimental 26.3 MobileGlues EGL bridge");
    });
}
