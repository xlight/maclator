//! Opt-in hot-block profiling support (task 1.1).
//!
//! Enabled only by `MACLATOR_HOTBLOCKS=1` at process start.  A dedicated
//! monitor thread (created only in this mode) waits for SIGUSR2 requests and
//! writes an atomic snapshot of the JIT/AOT host code map.  It never changes
//! generated code and does no work in the default (profiling-off) path.

use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

/// Per-block AOT metadata read from the optional profiling sidecar.
#[derive(Clone, Copy)]
pub struct AotProfileUnit {
    pub pc: u64,
    pub host_start: u64,
    pub host_end: u64,
    pub hot_end: Option<u64>,
    pub host_insn: Option<u64>,
    pub guest_insn: Option<u64>,
    pub roles: Option<[u64; 6]>,
}

static ENABLED: AtomicBool = AtomicBool::new(false);
static SNAPSHOT_REQ: AtomicBool = AtomicBool::new(false);
static SNAPSHOT_SEQ: AtomicU64 = AtomicU64::new(0);
static CODE_DUMP_PCS: OnceLock<Mutex<Vec<u64>>> = OnceLock::new();
static AOT_UNITS: OnceLock<Mutex<Vec<AotProfileUnit>>> = OnceLock::new();

/// Called once early in process startup, before any signal handler is installed.
pub fn init() {
    let on = std::env::var("MACLATOR_HOTBLOCKS").ok().as_deref() == Some("1");
    ENABLED.store(on, Ordering::SeqCst);
    if !on {
        return;
    }
    match std::thread::Builder::new()
        .name("maclator-hotblocks".into())
        .spawn(monitor_loop)
    {
        Ok(_) => {}
        Err(e) => eprintln!("[hotblocks] monitor thread failed: {e}"),
    }
}

pub fn enabled() -> bool {
    ENABLED.load(Ordering::Relaxed)
}

/// Profiling-only opt-in (`MACLATOR_HOTBLOCKS_CODE=<file>`): a text file with one
/// guest entry PC (hex) per line.  After every snapshot the monitor also writes
/// the hot host bytes of those units to /tmp/maclator-hotblocks-<pid>-code.txt so
/// the static gate can disassemble exactly the code the process executed.
fn code_dump_pcs() -> &'static Mutex<Vec<u64>> {
    CODE_DUMP_PCS.get_or_init(|| {
        let mut v = Vec::new();
        if enabled() {
            if let Ok(path) = std::env::var("MACLATOR_HOTBLOCKS_CODE") {
                if let Ok(text) = std::fs::read_to_string(path) {
                    for line in text.lines() {
                        let t = line.trim().trim_start_matches("0x");
                        if let Ok(pc) = u64::from_str_radix(t, 16) {
                            v.push(pc);
                        }
                    }
                }
            }
        }
        Mutex::new(v)
    })
}

/// Async-signal-safe request.  Does nothing unless profiling mode is enabled.
pub fn request_snapshot() {
    if enabled() {
        SNAPSHOT_REQ.store(true, Ordering::Release);
    }
}

/// AOT cache loader calls this only after copying a cache into the code cache.
/// Each entry is (guest pc, host start, host end) and covers the whole guest
/// block's host range (a chunk may contain many blocks).
pub fn record_aot_blocks(blocks: Vec<AotProfileUnit>) {
    if !enabled() {
        return;
    }
    let m = AOT_UNITS.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(mut v) = m.lock() {
        v.extend(blocks);
    }
}

fn monitor_loop() {
    while enabled() {
        if SNAPSHOT_REQ.swap(false, Ordering::AcqRel) {
            if let Err(e) = write_snapshot() {
                eprintln!("[hotblocks] snapshot failed: {e}");
            }
            if let Err(e) = write_code_dump() {
                eprintln!("[hotblocks] code dump failed: {e}");
            }
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// Stable on-disk snapshot format (line-oriented; parsed by bench/hotblocks.py).
/// Paths are the rest of the `exe_path` line after the first space.
fn write_snapshot() -> std::io::Result<()> {
    let pid = std::process::id();
    let exe = std::env::current_exe().ok();
    let (exe_path, exe_size, exe_mtime_ns) = match &exe {
        Some(p) => {
            let meta = std::fs::metadata(p).ok();
            let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
            let mtime = meta
                .as_ref()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos() as u64)
                .unwrap_or(0);
            (p.to_string_lossy().into_owned(), size, mtime)
        }
        None => (String::new(), 0, 0),
    };
    let seq = SNAPSHOT_SEQ.fetch_add(1, Ordering::SeqCst) + 1;
    let timestamp_ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let (cc_base, cc_cursor) = crate::jit::profile_code_cache_extents();

    let mut units: Vec<(u64, u64, u64, &'static str, String)> = crate::jit::profile_jit_units()
        .into_iter()
        .map(|(hs, he, pc, hot_end, host_insn, guest_insn, roles)| {
            (hs, he, pc, "JIT", format!("{hot_end:#x} {host_insn} {guest_insn} {} {} {} {} {} {}", roles[0], roles[1], roles[2], roles[3], roles[4], roles[5]))
        })
        .collect();
    if let Some(m) = AOT_UNITS.get() {
        if let Ok(v) = m.lock() {
            for u in v.iter() {
                // AOT per-block hot boundary/static counts arrive via the
                // profiling sidecar (task 1.2); until then they are unknown,
                // not numeric zero.
                let counts = match (u.hot_end, u.host_insn, u.guest_insn, u.roles) {
                    (Some(hot), Some(host), Some(guest), Some(r)) => {
                        format!("{hot:#x} {host} {guest} {} {} {} {} {} {}", r[0], r[1], r[2], r[3], r[4], r[5])
                    }
                    _ => "unknown unknown unknown unknown unknown unknown unknown unknown unknown".to_string(),
                };
                units.push((u.host_start, u.host_end, u.pc, "AOT", counts));
            }
        }
    }
    units.sort_by_key(|u| u.0);

    let path = format!("/tmp/maclator-hotblocks-{pid}.txt");
    let tmp = format!("{path}.tmp");
    let f = std::fs::File::create(&tmp)?;
    // Half a million AOT units at one write(2) per line took tens of seconds
    // (observed with alacritty: ~500k units), delaying the freshness handshake
    // after the sample window.  Buffer the whole file and write it in one go.
    let mut f = std::io::BufWriter::with_capacity(64 << 20, f);
    writeln!(f, "MACLATOR-HOTBLOCKS 3")?;
    writeln!(f, "pid {pid}")?;
    writeln!(f, "seq {seq}")?;
    writeln!(f, "timestamp_ns {timestamp_ns}")?;
    writeln!(f, "exe_size {exe_size}")?;
    writeln!(f, "exe_mtime_ns {exe_mtime_ns}")?;
    writeln!(f, "exe_path {exe_path}")?;
    writeln!(f, "code_cache_base {cc_base:#x}")?;
    writeln!(f, "code_cache_cursor {cc_cursor:#x}")?;
    writeln!(f, "units {}", units.len())?;
    for (hs, he, pc, kind, counts) in units {
        writeln!(f, "unit {hs:#x} {he:#x} {pc:#x} {kind} {counts}")?;
    }
    f.flush()?;
    drop(f);
    std::fs::rename(&tmp, &path)
}

/// Dump the hot host bytes of the requested guest entries (profiling mode only).
fn write_code_dump() -> std::io::Result<()> {
    let pcs = code_dump_pcs().lock().map(|v| v.clone()).unwrap_or_default();
    if pcs.is_empty() {
        return Ok(());
    }
    let pid = std::process::id();
    let path = format!("/tmp/maclator-hotblocks-{pid}-code.txt");
    let tmp = format!("{path}.tmp");
    let f = std::fs::File::create(&tmp)?;
    let mut f = std::io::BufWriter::new(f);
    for (hs, he, pc, _hot_end, _hi, _gi, _roles) in crate::jit::profile_jit_units() {
        if !pcs.contains(&pc) || he <= hs || he - hs > (1 << 20) {
            continue;
        }
        let bytes = unsafe { std::slice::from_raw_parts(hs as *const u8, (he - hs) as usize) };
        write!(f, "code {pc:#x} {} ", bytes.len())?;
        for b in bytes {
            write!(f, "{b:02x}")?;
        }
        writeln!(f)?;
    }
    if let Some(m) = AOT_UNITS.get() {
        if let Ok(v) = m.lock() {
            for u in v.iter() {
                if !pcs.contains(&u.pc) || u.host_end <= u.host_start || u.host_end - u.host_start > (1 << 20) {
                    continue;
                }
                let bytes = unsafe { std::slice::from_raw_parts(u.host_start as *const u8, (u.host_end - u.host_start) as usize) };
                write!(f, "code {:#x} {} ", u.pc, bytes.len())?;
                for b in bytes {
                    write!(f, "{b:02x}")?;
                }
                writeln!(f)?;
            }
        }
    }
    f.flush()?;
    drop(f);
    std::fs::rename(&tmp, &path)
}

#[cfg(test)]
mod tests {
    #[test]
    fn snapshot_request_is_a_noop_when_disabled() {
        // enabled() is false in tests (MACLATOR_HOTBLOCKS unset); a request
        // must not flip the flag.
        assert!(!super::enabled());
        super::request_snapshot();
        assert!(!super::SNAPSHOT_REQ.load(std::sync::atomic::Ordering::Acquire));
    }
}
