// mclglbridge.m — GL present bridge HOST side (P1-1.2b prototype).
//
// Loaded by maclator (dlopen) when MACLATOR_GPU_GL=1. Owns a native NSWindow+CAMetalLayer
// (the Chromium-proven presentation path) and presents IOSurface contents the shim sends.
//
// Exported entry: mclgl_call(uint64_t op, uint64_t a, uint64_t b) — called from maclator
// host code (Rust side) on behalf of the shim svc.
//   op 1 = PROXY_SHOW  a=width b=height  → create/show proxy window filled magenta
//   op 2 = PROXY_BLIT  a=sid             → present IOSurface(sid) into the proxy window

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <stdio.h>

static NSWindow *g_win = nil;
static CALayer *g_layer = nil;

static void ensure_window(uint32_t w, uint32_t h) {
    if (g_win) return;
    [NSApplication sharedApplication];
    if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp activateIgnoringOtherApps:YES];
    }
    NSRect frame = NSMakeRect(880, 400, w, h);
    g_win = [[NSWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    [g_win setTitle:@"Maclator GL Proxy"];
    g_layer = [CALayer layer];
    g_layer.frame = NSMakeRect(0, 0, w, h);
    NSView *cv = [g_win contentView];
    cv.wantsLayer = YES;
    cv.layer = g_layer;
    [g_win orderFrontRegardless];
    fprintf(stderr, "[mclglbridge] proxy window %ux%u shown\n", w, h);
}

static void fill_magenta(CALayer *layer, uint32_t w, uint32_t h) {
    size_t bpr = w * 4;
    NSDictionary *props = @{
        @"IOSurfaceWidth": @(w), @"IOSurfaceHeight": @(h),
        @"IOSurfaceBytesPerRow": @(bpr), @"IOSurfaceBytesPerElement": @(4)};
    IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    IOSurfaceLock(s, 0, NULL);
    unsigned char *px = (unsigned char *)IOSurfaceGetBaseAddress(s);
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
        unsigned char *p = px + y * bpr + x * 4;
        p[0] = 0xFF; p[1] = 0x00; p[2] = 0xFF; p[3] = 0xFF;
    }
    IOSurfaceUnlock(s, 0, NULL);
    layer.contents = (__bridge id)s;
    [layer setNeedsDisplay];
}

static void blit_sid(uint32_t sid) {
    if (!g_win) { fprintf(stderr, "[mclglbridge] blit before show\n"); return; }
    static CFTypeRef (*lookup)(uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lookup = dlsym(RTLD_DEFAULT, "IOSurfaceLookup"); });
    CFTypeRef s = lookup ? lookup(sid) : NULL;
    if (!s) { fprintf(stderr, "[mclglbridge] lookup sid=%u failed\n", sid); return; }
    g_layer.contents = (__bridge id)s; // CFRelease below drops our ref; layer keeps its own
    [g_layer setNeedsDisplay];
    fprintf(stderr, "[mclglbridge] blit sid=%u done\n", sid);
}

void *mclgl_call(uint64_t op, uint64_t a, uint64_t b) {
    @autoreleasepool {
        switch (op) {
        case 1: ensure_window((uint32_t)a, (uint32_t)b); fill_magenta(g_layer, (uint32_t)a, (uint32_t)b); break;
        case 2: blit_sid((uint32_t)a); break;
        default: fprintf(stderr, "[mclglbridge] unknown op %llu\n", (unsigned long long)op);
        }
    }
    return NULL;
}
