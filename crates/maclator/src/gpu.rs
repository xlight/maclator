//! GPU passthrough: Metal calls made by the arm64 guest are executed on the host GPU.
//!
//! An injected arm64 shim (`libmclmetal.dylib`, DYLD_INSERT_LIBRARIES) turns Metal API use into
//! RPCs and traps into Maclator with `svc #0x80` and x16 = `SYS_MCL_HOSTCALL`
//! (x0 = op, x1 = request pointer, x2 = request length; result x0 = reply pointer, x1 = length).
//! The x86-64 half (`libmclbridge.dylib`, loaded lazily on the first call) owns the real Metal
//! objects and performs the calls. The guest lives in this process's address space, so guest
//! pointers (texture data, `MTLBuffer.contents`, ...) are valid on the host as they are.

use maclator_core::cpu::Cpu;
use std::ffi::CString;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

pub const SYS_MCL_HOSTCALL: u64 = 0x4D43;

type CallFn = unsafe extern "C" fn(op: u64, input: *const u8, len: u64, outlen: *mut u64) -> *mut u8;

const SHIM_NAME: &str = "libmclmetal.dylib";
const BRIDGE_NAME: &str = "libmclbridge.dylib";

// GL present bridge (gl-present-bridge change, P0-0.2). The GL shim interposes the
// runtime-dlsym'd CGL API surface (CFBundleGetFunctionPointerForName) plus NSOpenGLContext,
// mirroring the Metal shim's transport. Default off; enabled with MACLATOR_GPU_GL=1.
const GL_SHIM_NAME: &str = "libmclgl.dylib";
const GL_BRIDGE_NAME: &str = "libmclglbridge.dylib";

/// GL present bridge is explicitly enabled (default off).
pub fn gpu_gl_enabled() -> bool {
    static E: OnceLock<bool> = OnceLock::new();
    *E.get_or_init(|| std::env::var("MACLATOR_GPU_GL").as_deref() == Ok("1"))
}

fn gl_shim_path() -> Option<String> {
    find(GL_SHIM_NAME).map(|p| p.to_string_lossy().into_owned())
}

/// Add the GL shim to the guest's DYLD_INSERT_LIBRARIES (after the Metal shim if any).
pub fn inject_gl(envp: &mut Vec<String>) -> bool {
    if !gpu_gl_enabled() {
        return false;
    }
    let Some(shim) = gl_shim_path() else {
        eprintln!("maclator: MACLATOR_GPU_GL=1 but {} not found", GL_SHIM_NAME);
        return false;
    };
    if let Some(e) = envp.iter_mut().find(|e| e.starts_with("DYLD_INSERT_LIBRARIES=")) {
        if !e.contains(&shim) {
            e.push(':');
            e.push_str(&shim);
        }
    } else {
        envp.push(format!("DYLD_INSERT_LIBRARIES={shim}"));
    }
    if let Some(dir) = find(GL_BRIDGE_NAME) {
        if !envp.iter().any(|e| e.starts_with("MACLATOR_GPU_GL_BRIDGE=")) {
            envp.push(format!("MACLATOR_GPU_GL_BRIDGE={}", dir.to_string_lossy()));
        }
    }
    true
}

// --- Host-side GL bridge (libmclglbridge.dylib) — P1-1.2b proxy window ---

type GlProxyFn = unsafe extern "C" fn(op: u64, a: u64, b: u64) -> *mut u8;

static GL_BRIDGE: OnceLock<Option<GlProxyFn>> = OnceLock::new();

fn gl_bridge() -> Option<GlProxyFn> {
    *GL_BRIDGE.get_or_init(|| unsafe {
        let path = std::env::var("MACLATOR_GPU_GL_BRIDGE").ok().or_else(|| {
            find(GL_BRIDGE_NAME).map(|p| p.to_string_lossy().into_owned())
        })?;
        let c = CString::new(path.clone()).ok()?;
        let h = libc::dlopen(c.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
        if h.is_null() {
            let e = libc::dlerror();
            let msg = if e.is_null() { String::new() } else { std::ffi::CStr::from_ptr(e).to_string_lossy().into_owned() };
            eprintln!("maclator: cannot load GL bridge {path}: {msg}");
            return None;
        }
        let f = libc::dlsym(h, b"mclgl_call\0".as_ptr() as *const libc::c_char);
        if f.is_null() {
            eprintln!("maclator: GL bridge {path} has no mclgl_call");
            return None;
        }
        Some(std::mem::transmute::<*mut libc::c_void, GlProxyFn>(f))
    })
}

/// Show the host proxy window (op 1). Called once when the GL bridge is enabled.
pub fn gl_proxy_show(w: u32, h: u32) -> bool {
    match gl_bridge() {
        Some(f) => { unsafe { f(1, w as u64, h as u64); } true }
        None => false,
    }
}

/// Present the guest IOSurface (by global id) into the proxy window (op 2).
pub fn gl_proxy_blit(sid: u32) -> bool {
    match gl_bridge() {
        Some(f) => { unsafe { f(2, sid as u64, 0); } true }
        None => false,
    }
}

/// Directories searched for the GPU libraries: $MACLATOR_GPU_DIR, next to the executable,
/// then ~/.maclator/gpu.
fn search_dirs() -> Vec<std::path::PathBuf> {
    let mut v = Vec::new();
    if let Some(d) = std::env::var_os("MACLATOR_GPU_DIR") {
        v.push(d.into());
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(d) = exe.parent() {
            v.push(d.to_path_buf());
            v.push(d.join("gpu"));
        }
    }
    // When developing from the source tree the shims live in ./gpu/out.
    if let Ok(cwd) = std::env::current_dir() {
        v.push(cwd.join("gpu/out"));
        v.push(cwd.join("gpu"));
    }
    if let Some(h) = std::env::var_os("HOME") {
        v.push(std::path::Path::new(&h).join(".maclator/gpu"));
    }
    v
}

fn find(name: &str) -> Option<std::path::PathBuf> {
    search_dirs().into_iter().map(|d| d.join(name)).find(|p| p.is_file())
}

/// Path of the guest shim to inject, if the GPU libraries are installed.
pub fn shim_path() -> Option<String> {
    find(SHIM_NAME).map(|p| p.to_string_lossy().into_owned())
}

/// GUI window-show shim (`libmclgui.dylib`, arm64, guest side). Independent of the Metal
/// bridge: it is injected whenever MACLATOR_GUI_FIX or MACLATOR_GUI_DEBUG asks for it, so the
/// window-show chain can be diagnosed/fixed without enabling the Metal bridge (design D3).
const GUI_SHIM_NAME: &str = "libmclgui.dylib";

/// Read one MACLATOR_GUI_* switch as an on/off value. Only "1", "true" and "on" enable it, so
/// that "0" (and anything else) is a definite off rather than a stale export.
pub fn gui_switch(name: &str) -> bool {
    std::env::var(name).ok().map(|v| matches!(v.trim(), "1" | "true" | "on")).unwrap_or(false)
}

/// True when the GUI window-show shim should be injected (fix or debug requested).
pub fn gui_shim_wanted() -> bool {
    gui_switch("MACLATOR_GUI_FIX") || gui_switch("MACLATOR_GUI_DEBUG")
}

pub fn gui_shim_path() -> Option<String> {
    find(GUI_SHIM_NAME).map(|p| p.to_string_lossy().into_owned())
}

/// Add the GUI window-show shim to the guest's DYLD_INSERT_LIBRARIES. Appends to the existing
/// list (the Metal shim, if any, stays first) so both shims can coexist. Returns false only when
/// the shim was requested but is not installed.
pub fn inject_gui(envp: &mut Vec<String>) -> bool {
    let Some(shim) = gui_shim_path() else { return false };
    add_insert_library(envp, &shim);
    true
}

/// Append one dylib to DYLD_INSERT_LIBRARIES in the guest environment, creating the variable if
/// absent and avoiding duplicates. Shared by the Metal and GUI shims.
fn add_insert_library(envp: &mut Vec<String>, shim: &str) {
    if let Some(e) = envp.iter_mut().find(|e| e.starts_with("DYLD_INSERT_LIBRARIES=")) {
        if !e.contains(&format!(":{shim}")) && !e.ends_with(&format!("={shim}")) {
            e.push(':');
            e.push_str(shim);
        }
    } else {
        envp.push(format!("DYLD_INSERT_LIBRARIES={shim}"));
    }
}

/// Add the shim to the guest's DYLD_INSERT_LIBRARIES.
pub fn inject(envp: &mut Vec<String>) -> bool {
    let Some(shim) = shim_path() else { return false };
    add_insert_library(envp, &shim);
    if let Some(dir) = find(BRIDGE_NAME) {
        if !envp.iter().any(|e| e.starts_with("MACLATOR_GPU_BRIDGE=")) {
            envp.push(format!("MACLATOR_GPU_BRIDGE={}", dir.to_string_lossy()));
        }
    }
    true
}

static BRIDGE: OnceLock<Option<(CallFn, Option<extern "C" fn()>)>> = OnceLock::new();

fn bridge() -> Option<(CallFn, Option<extern "C" fn()>)> {
    *BRIDGE.get_or_init(|| {
        let path = std::env::var("MACLATOR_GPU_BRIDGE").ok().or_else(|| find(BRIDGE_NAME).map(|p| p.to_string_lossy().into_owned()))?;
        let c = CString::new(path.clone()).ok()?;
        unsafe {
            let h = libc::dlopen(c.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
            if h.is_null() {
                let e = libc::dlerror();
                let msg = if e.is_null() { String::new() } else { std::ffi::CStr::from_ptr(e).to_string_lossy().into_owned() };
                eprintln!("maclator: cannot load GPU bridge {path}: {msg}");
                return None;
            }
            let f = libc::dlsym(h, b"mcl_call\0".as_ptr() as *const libc::c_char);
            if f.is_null() {
                eprintln!("maclator: GPU bridge {path} has no mcl_call");
                return None;
            }
            let w = libc::dlsym(h, b"mcl_warmup\0".as_ptr() as *const libc::c_char);
            let warm = if w.is_null() { None } else { Some(std::mem::transmute::<*mut libc::c_void, extern "C" fn()>(w)) };
            Some((std::mem::transmute::<*mut libc::c_void, CallFn>(f), warm))
        }
    })
}

/// Hand-off state between a guest thread and its dedicated bridge thread. Both sides spin briefly
/// (a bridged call is usually answered within microseconds) and then park; `unpark` tokens make the
/// park/unpark pairing race-free.
struct Shared {
    /// 0 idle, 1 request posted, 2 reply ready, 3 shut down
    state: AtomicU32,
    op: AtomicU64,
    input: AtomicU64,
    len: AtomicU64,
    out_p: AtomicU64,
    out_n: AtomicU64,
    bridge_parked: AtomicBool,
    caller_parked: AtomicBool,
}

/// Host frameworks (CoreFoundation, XPC, Metal) must never run on a guest thread: the kernel
/// keeps one special reply port per thread, which the guest's libxpc and the host's libxpc would
/// both cache and recycle, breaking the guest's XPC calls (MACH_RCV_INVALID_NOTIFY). So every
/// guest thread gets its own dedicated bridge thread and hands its calls over.
struct BridgeThread {
    sh: Arc<Shared>,
    bridge: std::thread::Thread,
    caller: std::thread::Thread,
}

/// Spin budgets in microseconds, `MACLATOR_GPU_SPIN=caller,bridge` (default 20,20; 0,0 = always park).
fn spin_budgets() -> (Duration, Duration) {
    static B: OnceLock<(Duration, Duration)> = OnceLock::new();
    *B.get_or_init(|| {
        let (c, b) = std::env::var("MACLATOR_GPU_SPIN")
            .ok()
            .and_then(|v| {
                let mut it = v.split(',').filter_map(|x| x.trim().parse::<u64>().ok());
                Some((it.next()?, it.next()?))
            })
            .unwrap_or((20, 20));
        (Duration::from_micros(c), Duration::from_micros(b))
    })
}

/// Spin (bounded in time), then park, until `done()`; `flag` tells the other side an unpark is needed.
fn wait_for(done: impl Fn() -> bool, flag: &AtomicBool, spin: Duration) {
    let t0 = Instant::now();
    let mut n = 0u32;
    loop {
        if done() {
            return;
        }
        n += 1;
        if n & 63 != 0 || t0.elapsed() < spin {
            std::hint::spin_loop();
            continue;
        }
        flag.store(true, Ordering::SeqCst);
        if done() {
            flag.store(false, Ordering::SeqCst);
            return;
        }
        std::thread::park();
        flag.store(false, Ordering::SeqCst);
    }
}

impl BridgeThread {
    fn spawn(f: CallFn) -> BridgeThread {
        let sh = Arc::new(Shared {
            state: AtomicU32::new(0),
            op: AtomicU64::new(0),
            input: AtomicU64::new(0),
            len: AtomicU64::new(0),
            out_p: AtomicU64::new(0),
            out_n: AtomicU64::new(0),
            bridge_parked: AtomicBool::new(false),
            caller_parked: AtomicBool::new(false),
        });
        let caller = std::thread::current();
        let sh2 = sh.clone();
        let h = std::thread::Builder::new()
            .name("maclator-gpu".into())
            .stack_size(8 << 20)
            .spawn({
                let caller = caller.clone();
                move || loop {
                    wait_for(|| matches!(sh2.state.load(Ordering::Acquire), 1 | 3), &sh2.bridge_parked, spin_budgets().1);
                    if sh2.state.load(Ordering::Acquire) == 3 {
                        return;
                    }
                    let mut outlen = 0u64;
                    let p = unsafe {
                        f(sh2.op.load(Ordering::Relaxed), sh2.input.load(Ordering::Relaxed) as *const u8, sh2.len.load(Ordering::Relaxed), &mut outlen)
                    };
                    sh2.out_p.store(p as u64, Ordering::Relaxed);
                    sh2.out_n.store(outlen, Ordering::Relaxed);
                    sh2.state.store(2, Ordering::SeqCst);
                    if sh2.caller_parked.load(Ordering::SeqCst) {
                        caller.unpark();
                    }
                }
            })
            .expect("spawn GPU bridge thread");
        BridgeThread { sh, bridge: h.thread().clone(), caller }
    }

    fn call(&self, op: u64, input: u64, len: u64) -> (u64, u64) {
        let sh = &self.sh;
        sh.op.store(op, Ordering::Relaxed);
        sh.input.store(input, Ordering::Relaxed);
        sh.len.store(len, Ordering::Relaxed);
        sh.state.store(1, Ordering::SeqCst);
        if sh.bridge_parked.load(Ordering::SeqCst) {
            self.bridge.unpark();
        }
        wait_for(|| sh.state.load(Ordering::Acquire) == 2, &sh.caller_parked, spin_budgets().0);
        let r = (sh.out_p.load(Ordering::Relaxed), sh.out_n.load(Ordering::Relaxed));
        sh.state.store(0, Ordering::Release);
        r
    }
}

impl Drop for BridgeThread {
    fn drop(&mut self) {
        self.sh.state.store(3, Ordering::SeqCst);
        self.bridge.unpark();
        let _ = &self.caller;
    }
}

thread_local! {
    static BRIDGE_THREAD: std::cell::RefCell<Option<BridgeThread>> = const { std::cell::RefCell::new(None) };
}

fn call_on_bridge_thread(f: CallFn, op: u64, input: u64, len: u64) -> Option<(u64, u64)> {
    BRIDGE_THREAD.with(|b| {
        let mut b = b.borrow_mut();
        let bt = b.get_or_insert_with(|| BridgeThread::spawn(f));
        Some(bt.call(op, input, len))
    })
}

/// Load the host bridge and warm the GPU up before the guest starts (see `mcl_warmup`).
pub fn preload() {
    if let Some((_, Some(warm))) = bridge() {
        // Run on a scratch thread so the main thread's per-thread kernel state stays untouched.
        let _ = std::thread::Builder::new().stack_size(8 << 20).spawn(move || warm()).map(|h| h.join());
    }
}

/// Handle the guest's host-call trap.
pub fn hostcall(cpu: &mut Cpu) {
    let Some((f, _)) = bridge() else {
        cpu.x[0] = libc::ENOSYS as u64;
        cpu.cf = 1;
        return;
    };
    match call_on_bridge_thread(f, cpu.x[0], cpu.x[1], cpu.x[2]) {
        Some((p, n)) => {
            cpu.x[0] = p;
            cpu.x[1] = n;
            cpu.cf = 0;
        }
        None => {
            cpu.x[0] = libc::EIO as u64;
            cpu.cf = 1;
        }
    }
}
