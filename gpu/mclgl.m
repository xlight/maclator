// mclgl.m — P1 overlay approach: CGImage of the GL backbuffer, placed on the WINDOW
// root layer (above the opaque GL backing layer) at zPosition 9999.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void (*orig_flushBuffer)(id, SEL);
static CALayer *g_overlay = nil;
static int g_w = 0, g_h = 0;
static unsigned char *g_buf = NULL;

static void present_overlay(NSOpenGLContext *ctx, id self, SEL _cmd) {
    @autoreleasepool {
        NSView *view = ctx.view;
        if (!view) return;
        NSWindow *win = view.window;
        if (!win) return;
        NSRect wb = win.frame;
        int w = (int)wb.size.width, h = (int)wb.size.height;
        if (w <= 0 || h <= 0) return;
        if (!g_overlay) {
            g_overlay = [CALayer layer];
            g_overlay.zPosition = 9999;
            g_overlay.frame = NSMakeRect(0, 0, w, h);
            [view.layer.superlayer addSublayer:g_overlay];
            fprintf(stderr, "[mclgl] overlay added to root layer (w=%d h=%d)\n", w, h);
        }
        if (w != g_w || h != g_h) {
            free(g_buf); g_buf = (unsigned char*)malloc((size_t)w * 4 * h);
            g_w = w; g_h = h;
            g_overlay.frame = NSMakeRect(0, 0, w, h);
        }
        if (!g_buf) return;
        if (orig_flushBuffer) orig_flushBuffer(self, _cmd); // completes GL pipeline
        glPixelStorei(GL_PACK_ALIGNMENT, 1);
        glReadPixels(0, 0, (GLsizei)w, (GLsizei)h, GL_BGRA, GL_UNSIGNED_BYTE, g_buf);
        size_t bpr = (size_t)w * 4;
        unsigned char *flipped = (unsigned char*)malloc(bpr * h);
        for (int y = 0; y < h; y++) memcpy(flipped + (size_t)y * bpr, g_buf + (size_t)(h - 1 - y) * bpr, bpr);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, flipped, bpr * h, NULL);
        CGImageRef img = CGImageCreate(w, h, 8, 32, bpr, cs,
            kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little,
            prov, NULL, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(prov);
        CGColorSpaceRelease(cs);
        if (img) {
            g_overlay.contents = (__bridge id)img;
            CFRelease(img);
            static int logged = 0;
            if (logged < 2) { logged++; fprintf(stderr, "[mclgl] CGImage present w=%d h=%d\n", w, h); }
        }
    }
}

void my_flushBuffer(id self, SEL _cmd) {
    present_overlay((NSOpenGLContext *)self, self, _cmd);
}

__attribute__((constructor)) static void mclgl_init(void) {
    fprintf(stderr, "[mclgl] overlay shim loaded\n");
    Class cls = NSClassFromString(@"NSOpenGLContext");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, @selector(flushBuffer));
    if (!m) return;
    orig_flushBuffer = (void (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)present_overlay ? (void (*)(id, SEL))my_flushBuffer : NULL);
    method_setImplementation(m, (IMP)my_flushBuffer);
    fprintf(stderr, "[mclgl] flushBuffer replaced by overlay\n");
}
