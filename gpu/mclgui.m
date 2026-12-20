// mclgui.m — window-show chain shim (gui-window-show-chain).
//
// Guest-side (arm64) diagnostic for the window display chain. Loaded via DYLD_INSERT_LIBRARIES
// when MACLATOR_GUI_FIX / MACLATOR_GUI_DEBUG is set (see gpu.rs::inject_gui). With
// MACLATOR_GUI_DEBUG=1 it only RECORDS; it never changes behaviour.
//
// Three layers (design D1):
//   render : -[NSOpenGLContext flushBuffer] — glReadPixels readback taken BEFORE the original
//            call (flushBuffer swaps buffers; reading afterwards is undefined) + a layer-tree
//            dump at that moment (fork P0-c probe).
//   content: contentView / CALayer / NSOpenGLContext setView: — where the content could detach
//            from the on-screen frame.
//   frame  : NSWindow center/orderFront/... (already proven healthy for Alacritty; kept as the
//            secondary record).
// Every record carries the CG window list of this process under BOTH queries, because
// kCGWindowIsOnscreen only exists in the optionOnScreenOnly result.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>

static int g_debug = 0;
static int g_frames = 0;
static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char *fmt, ...) {
    if (!g_debug) return;
    va_list ap; va_start(ap, fmt);
    pthread_mutex_lock(&g_log_lock);
    // Monotonic milliseconds since shim load, so frame intervals can be read off the log.
    static struct timespec t0;
    static int t0_set = 0;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (!t0_set) { t0 = now; t0_set = 1; }
    long long ms = (now.tv_sec - t0.tv_sec) * 1000LL + (now.tv_nsec - t0.tv_nsec) / 1000000;
    fprintf(stderr, "[mclgui %8lldms] ", ms);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    fflush(stderr);
    pthread_mutex_unlock(&g_log_lock);
    va_end(ap);
}

static BOOL env_on(const char *name) {
    const char *v = getenv(name);
    if (!v || !*v) return NO;
    return !strcmp(v, "1") || !strcmp(v, "true") || !strcmp(v, "on");
}

// ---- CG window list (both queries) -------------------------------------------------------

static void cg_line(NSDictionary *d) {
    NSDictionary *b = d[(id)kCGWindowBounds];
    // The bounds dictionary uses plain string keys ("X", "Y", "Width", "Height").
    NSString *line = [NSString stringWithFormat:
        @"    cg num=%@ bounds=(%@,%@ %@x%@) onscreen=%@ mem=%@ store=%@",
        d[(id)kCGWindowNumber] ?: @"?", b[@"X"] ?: @"?", b[@"Y"] ?: @"?",
        b[@"Width"] ?: @"?", b[@"Height"] ?: @"?",
        d[(id)kCGWindowIsOnscreen] ?: @"-", d[(id)kCGWindowMemoryUsage] ?: @"?",
        d[(id)kCGWindowStoreType] ?: @"?"];
    logf_("%s", line.UTF8String);
}

static void dump_cg_windows(const char *tag) {
    if (!g_debug) return;
    pid_t pid = getpid();
    // Inside a translated guest the Window Server may register windows under the host process,
    // so match on the owner name as well as the pid.
    NSString *owner_name = NSBundle.mainBundle.infoDictionary[@"CFBundleName"] ?: @"";
    if (owner_name.length == 0) owner_name = [NSString stringWithUTF8String:getprogname() ?: ""];
    CFArrayRef lists[2];
    lists[0] = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    lists[1] = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    static const char *names[2] = { "optionOnScreenOnly", "optionAll" };
    for (int i = 0; i < 2; i++) {
        NSArray *arr = CFBridgingRelease(lists[i]);
        int n = 0;
        for (NSDictionary *d in arr) {
            NSNumber *opid = d[(id)kCGWindowOwnerPID];
            NSString *oname = d[(id)kCGWindowOwnerName];
            BOOL by_pid = opid && opid.intValue == (int)pid;
            BOOL by_name = oname && owner_name.length && [oname caseInsensitiveCompare:owner_name] == NSOrderedSame;
            if (!by_pid && !by_name) continue;
            if (n == 0) logf_("  cg[%s] (%s):", names[i], tag);
            cg_line(d);
            n++;
        }
        if (n == 0) logf_("  cg[%s] (%s): <none for pid %d / owner %s>", names[i], tag, (int)pid, owner_name.UTF8String ?: "?");
    }
}

// ---- helpers -----------------------------------------------------------------------------

static NSString *desc_or_nil(id o) {
    if (!o) return @"(nil)";
    return [NSString stringWithFormat:@"%@ <%p>", [o class], o];
}

// logf_ is printf-style: convert ObjC descriptions to UTF-8 before passing them as %s. The
// returned strings are autoreleased, which is fine for logging on the calling thread.
static const char *cls(id o) { return o ? NSStringFromClass([o class]).UTF8String : "nil"; }
static const char *rect(NSRect r) { return NSStringFromRect(r).UTF8String; }

static void dump_layer_tree(NSWindow *win, NSView *view) {
    if (!g_debug) return;
    logf_("  layer: view=%s wantsLayer=%d", cls(view), (int)view.wantsLayer);
    CALayer *layer = view.layer;
    int depth = 0;
    for (CALayer *l = layer; l && depth < 8; l = l.superlayer, depth++) {
        logf_("  layer[%d]: %s frame=%s contents=%s sublayers=%lu", depth, cls(l),
              rect(l.frame), desc_or_nil(l.contents).UTF8String,
              (unsigned long)l.sublayers.count);
    }
    if (!layer) logf_("  layer: view has no layer (not layer-backed)");
    if (win) logf_("  window: %s frame=%s visible=%d", cls(win), rect(win.frame), (int)win.isVisible);
}

static unsigned long readback_checksum(NSOpenGLContext *ctx) {
    // Read a small patch of the CURRENT back buffer, before the original flushBuffer swaps.
    [ctx makeCurrentContext];
    while (glGetError() != GL_NO_ERROR) {}   // clear stale errors so the probe starts clean
    GLint rb = 0, fbo = 0;
    glGetIntegerv(GL_READ_BUFFER, &rb);
    GLenum probe_err = glGetError();          // recorded, not fatal
    if (probe_err == GL_NO_ERROR) glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
    static unsigned char buf[64 * 64 * 4];
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, 64, 64, GL_BGRA, GL_UNSIGNED_BYTE, buf);
    GLenum err = glGetError();               // error of glReadPixels itself
    unsigned long sum = 0;
    for (size_t i = 0; i < sizeof(buf); i++) sum += buf[i] * (i % 251 + 1);
    logf_("  readback: sum=%lu read_buffer=0x%x fbo=0x%x read_pixels_error=0x%x probe_error=0x%x", sum, rb, fbo, err, probe_err);
    return sum;
}

// ---- render layer: -[NSOpenGLContext flushBuffer] ------------------------------------------

static void (*orig_flushBuffer)(id, SEL);

static void my_flushBuffer(NSOpenGLContext *self, SEL _cmd) {
    int frame = ++g_frames;
    NSView *view = self.view;
    NSWindow *win = view.window;
    if (g_debug) {
        logf_("flush#%d ctx=%p view=%s window=%s", frame, self, cls(view), cls(win));
        if (view) readback_checksum(self);
        if (view) dump_layer_tree(win, view);
        dump_cg_windows("flush");
    }
    orig_flushBuffer(self, _cmd);
}

// ---- content layer -------------------------------------------------------------------------

static void (*orig_setView)(id, SEL, NSView *);
static void my_setView(NSOpenGLContext *self, SEL _cmd, NSView *view) {
    logf_("setView: ctx=%p view=%s", self, cls(view));
    orig_setView(self, _cmd, view);
    if (view) dump_layer_tree(view.window, view);
}

static void (*orig_setContents)(id, SEL, id);
static void my_setContents(CALayer *self, SEL _cmd, id contents) {
    orig_setContents(self, _cmd, contents);
    logf_("layer.setContents: layer=%s contents=%s superlayer=%s", cls(self), desc_or_nil(contents).UTF8String, cls(self.superlayer));
}

// ---- frame layer (secondary) ---------------------------------------------------------------

static void swizzle_frame(Class cls, SEL sel, void *imp, void **orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { logf_("frame: method %s not found on %s", sel_getName(sel), class_getName(cls)); return; }
    *orig = (void *)method_getImplementation(m);
    method_setImplementation(m, (IMP)imp);
}

static void (*orig_center)(id, SEL);
static void my_center(NSWindow *self, SEL _cmd) {
    NSArray *screens = [NSScreen screens];
    logf_("window.center: before=%s screens=%lu", rect(self.frame), (unsigned long)screens.count);
    orig_center(self, _cmd);
    logf_("window.center: after=%s visibleFrame0=%s", rect(self.frame),
          screens.count ? rect(((NSScreen *)screens[0]).visibleFrame) : "(no screens)");
}

static void log_order(const char *what, NSWindow *w) {
    logf_("window.%s: frame=%s visible=%d policy=%ld active=%d", what, rect(w.frame),
          (int)w.isVisible, (long)NSApp.activationPolicy, (int)NSApp.isActive);
    dump_cg_windows(what);
}

static void (*orig_orderFront)(id, SEL, id);
static void my_orderFront(NSWindow *self, SEL _cmd, id sender) {
    log_order("orderFront:", self); orig_orderFront(self, _cmd, sender); dump_cg_windows("after orderFront:");
}
static void (*orig_orderFrontRegardless)(id, SEL);
static void my_orderFrontRegardless(NSWindow *self, SEL _cmd) {
    log_order("orderFrontRegardless", self); orig_orderFrontRegardless(self, _cmd); dump_cg_windows("after orderFrontRegardless");
}
static void (*orig_makeKeyAndOrderFront)(id, SEL, id);
static void my_makeKeyAndOrderFront(NSWindow *self, SEL _cmd, id sender) {
    log_order("makeKeyAndOrderFront:", self); orig_makeKeyAndOrderFront(self, _cmd, sender); dump_cg_windows("after makeKeyAndOrderFront:");
}

// ---- run loop observation (why redraws are starved) --------------------------------------
//
// winit delivers RedrawRequested from the RunLoopObserver(beforeWaiting) callback
// (app_state.rs L369-390): request_redraw() pushes into pending_redraw and calls
// CFRunLoopWakeUp; the loop then wakes, fires beforeWaiting, and the pending redraws are
// dispatched there. If the wake does not reach the loop, or beforeWaiting stops firing, the
// redraws pile up unrendered — "PTY has data but only an occasional frame". So count both:
//   wakeups  = calls to CFRunLoopWakeUp (interposed)
//   waits    = beforeWaiting ticks of our own observer on the main loop
//   sources  = handled-by-sources ticks (how many loop turns processed events)

static _Atomic unsigned long g_wakeups, g_wait_ticks, g_source_ticks, g_flush_ts_last;
static CFRunLoopObserverRef g_observer;

static void observer_cb(CFRunLoopObserverRef obs, CFRunLoopActivity activity, void *info) {
    if (activity == kCFRunLoopBeforeWaiting) {
        g_wait_ticks++;
        if (g_debug && (g_wait_ticks % 50 == 1)) logf_("runloop: beforeWaiting tick=%lu wakeups=%lu sources=%lu flushes=%d",
                                                       g_wait_ticks, g_wakeups, g_source_ticks, g_frames);
    } else if (activity == kCFRunLoopAfterWaiting) {
        // no-op: kept symmetric so the observer is obviously about loop turns, not events
    }
}

void mclgui_CFRunLoopWakeUp(CFRunLoopRef rl) {
    if (rl == CFRunLoopGetMain()) g_wakeups++;
    CFRunLoopWakeUp(rl);
}
#define CFRunLoopWakeUp mclgui_CFRunLoopWakeUp

// ---- install -------------------------------------------------------------------------------

__attribute__((constructor)) static void mclgui_init(void) {
    g_debug = env_on("MACLATOR_GUI_DEBUG") ? 1 : 0;
    // MACLATOR_GUI_FIX without the shim installed must never be a silent no-op, so the shim
    // announces itself whenever it is injected at all.
    fprintf(stderr, "[mclgui] window-show shim loaded (debug=%d)\n", g_debug);
    if (!g_debug) return;

    Class ctx = NSClassFromString(@"NSOpenGLContext");
    if (ctx) {
        Method m = class_getInstanceMethod(ctx, @selector(flushBuffer));
        if (m) { orig_flushBuffer = (void (*)(id, SEL))method_getImplementation(m); method_setImplementation(m, (IMP)my_flushBuffer); }
        Method sv = class_getInstanceMethod(ctx, @selector(setView:));
        if (sv) { orig_setView = (void (*)(id, SEL, NSView *))method_getImplementation(sv); method_setImplementation(sv, (IMP)my_setView); }
    }
    Class layer = NSClassFromString(@"CALayer");
    if (layer) {
        Method sc = class_getInstanceMethod(layer, @selector(setContents:));
        if (sc) { orig_setContents = (void (*)(id, SEL, id))method_getImplementation(sc); method_setImplementation(sc, (IMP)my_setContents); }
    }
    // Our own observer on the main loop: tells us whether the loop keeps turning.
    g_observer = CFRunLoopObserverCreate(kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting,
                                          true /*repeats*/, 0 /*order*/, observer_cb, NULL);
    if (g_observer) CFRunLoopAddObserver(CFRunLoopGetMain(), g_observer, kCFRunLoopCommonModes);
    Class win = NSClassFromString(@"NSWindow");
    if (win) {
        swizzle_frame(win, @selector(center), (void *)my_center, (void **)&orig_center);
        swizzle_frame(win, @selector(orderFront:), (void *)my_orderFront, (void **)&orig_orderFront);
        swizzle_frame(win, @selector(orderFrontRegardless), (void *)my_orderFrontRegardless, (void **)&orig_orderFrontRegardless);
        swizzle_frame(win, @selector(makeKeyAndOrderFront:), (void *)my_makeKeyAndOrderFront, (void **)&orig_makeKeyAndOrderFront);
    }
    logf_("installed: flushBuffer/setView:/setContents:/center/orderFront*/makeKeyAndOrderFront: policy=%ld",
          (long)NSApp.activationPolicy);
}
