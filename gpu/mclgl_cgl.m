// mclgl_cgl.m — CGL interpose for path B (to be merged into mclgl.m when ANGLE lands).
//
// Interposes CFBundleGetFunctionPointerForName so that CGL* symbols resolve to
// ANGLE-EGL backed implementations instead of the broken Apple CGL upload path.
//
// Requires: ANGLE build products libEGL.dylib + libGLESv2.dylib at a known path
// (MACLATOR_ANGLE_DIR), present before first CGL resolution.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

static void *(*orig_bundle_fn)(CFBundleRef, CFStringRef);
static void *angle_libegl = NULL;
static int angle_tried = 0;

static void *angle_resolve(const char *symbol) {
    if (!angle_libegl && !angle_tried) {
        angle_tried = 1;
        const char *dir = getenv("MACLATOR_ANGLE_DIR");
        if (!dir) return NULL;
        char path[512];
        snprintf(path, sizeof(path), "%s/libEGL.dylib", dir);
        angle_libegl = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
        if (angle_libegl) fprintf(stderr, "[mclgl] ANGLE libEGL loaded: %s\n", path);
        else fprintf(stderr, "[mclgl] ANGLE libEGL load failed: %s\n", path);
    }
    if (!angle_libegl) return NULL;
    return dlsym(angle_libegl, symbol);
}

void *my_bundle_fn(CFBundleRef bundle, CFStringRef name) {
    if (name) {
        char buf[64];
        if (CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8) &&
            strncmp(buf, "CGL", 3) == 0) {
            void *angle_fn = angle_resolve(buf);
            if (angle_fn) return angle_fn;
        }
    }
    return orig_bundle_fn(bundle, name);
}

static void (*orig_flushBuffer)(id, SEL);
void my_flushBuffer(id self, SEL _cmd) {
    // Path B hook point: after ANGLE integration this delegates to eglSwapBuffers;
    // for now pass through to the original (broken) upload so behavior is unchanged.
    if (orig_flushBuffer) orig_flushBuffer(self, _cmd);
}

__attribute__((constructor)) static void mclgl_cgl_init(void) {
    Class cls = NSClassFromString(@"NSOpenGLContext");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, @selector(flushBuffer));
    if (!m) return;
    orig_flushBuffer = (void (*)(id, SEL))method_getImplementation(m);
    // NOTE: do NOT swizzle in this scaffold — activation deferred until ANGLE dylib
    // is present (mclgl_cgl.m is built into libmclgl.dylib at merge time).
    fprintf(stderr, "[mclgl_cgl] scaffold ready (pass-through)\n");
}
