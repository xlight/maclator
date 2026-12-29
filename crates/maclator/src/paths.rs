//! Guest path redirection.
//!
//! On an Intel Mac the arm64 dyld shared cache is not installed; the user
//! supplies it (e.g. extracted from an Apple Silicon IPSW of the same macOS
//! version) and points Maclator at it with `--sysroot`. dyld's lookups in the
//! standard cache directories are redirected there.

use std::sync::Mutex;
use std::path::{Component, Path, PathBuf};

static CACHE_DIR: Mutex<Option<String>> = Mutex::new(None);
static OVERLAY_ROOT: Mutex<Option<PathBuf>> = Mutex::new(None);

// Keep experimental Xcode components local to the emulated process. These
// prefixes contain the unmodified payloads of Xcode's prerequisite packages.
const OVERLAY_PREFIXES: &[&str] = &[
    "/Library/Developer/PrivateFrameworks",
    "/Library/Developer/DeviceKit",
    "/Library/Developer/CoreSimulator",
    "/Library/Developer/CoreDevice",
    "/Library/Apple",
    "/System/Library/CoreServices/CoreTypes.bundle",
];

const CACHE_PREFIXES: &[&str] = &[
    "/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld",
    "/System/Cryptexes/OS/System/Library/dyld",
    "/System/Library/dyld",
];

pub fn set_cache_dir(d: &str) {
    *CACHE_DIR.lock().unwrap() = Some(d.trim_end_matches('/').to_string());
}

pub fn set_overlay_root(d: &str) -> std::io::Result<()> {
    let root = std::fs::canonicalize(d)?;
    if !root.is_dir() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "overlay root is not a directory"));
    }
    *OVERLAY_ROOT.lock().unwrap() = Some(root);
    Ok(())
}

pub fn overlay_root() -> Option<PathBuf> {
    OVERLAY_ROOT.lock().unwrap().clone()
}

fn normalized_absolute(path: &str) -> Option<PathBuf> {
    if !path.starts_with('/') {
        return None;
    }
    let mut result = PathBuf::from("/");
    for c in Path::new(path).components() {
        match c {
            Component::RootDir | Component::CurDir => {},
            Component::Normal(part) => result.push(part),
            Component::ParentDir => { if !result.pop() { return None; } },
            Component::Prefix(_) => return None,
        }
    }
    Some(result)
}

fn component_path(path: &Path) -> bool {
    OVERLAY_PREFIXES.iter().any(|p| path.starts_with(p))
}

fn overlay_path(root: &Path, path: &str) -> Option<PathBuf> {
    let normalized = normalized_absolute(path)?;
    if !component_path(&normalized) {
        return None;
    }
    let candidate = root.join(normalized.strip_prefix("/").ok()?);
    // Do not follow the final symlink here: readlink/stat must still be routed
    // when the original payload contains a symlink to another guest path.
    std::fs::symlink_metadata(&candidate).ok()?;
    Some(candidate)
}

/// Translate a physical overlay path returned by the host into its guest name.
pub fn guest_path(path: &str) -> Option<String> {
    let root = overlay_root()?;
    let relative = Path::new(path).strip_prefix(root).ok()?;
    let guest = Path::new("/").join(relative);
    component_path(&guest).then(|| guest.to_string_lossy().into_owned())
}

/// If `path` should be redirected, return the replacement.
pub fn redirect(path: &str) -> Option<String> {
    if let Some(dir) = CACHE_DIR.lock().unwrap().clone() {
        for p in CACHE_PREFIXES {
            if let Some(rest) = path.strip_prefix(p) {
                if rest.is_empty() || rest.starts_with('/') {
                    return Some(format!("{dir}{rest}"));
                }
            }
        }
    }
    if let Some(root) = overlay_root() {
        if let Some(candidate) = overlay_path(&root, path) {
            return Some(candidate.to_string_lossy().into_owned());
        }
    }
    None
}

pub fn cache_dir() -> Option<String> {
    CACHE_DIR.lock().unwrap().clone()
}

/// Find a directory holding the arm64 dyld shared cache when `--sysroot` was not given:
/// `$MACLATOR_SYSROOT`, then `~/.maclator/sysroot` (a directory, or a file containing one),
/// then any `~/maclator-sysroot/*` subdirectory that has a `dyld_shared_cache_arm64e`.
pub fn discover_sysroot() -> Option<String> {
    let has_cache = |d: &std::path::Path| d.join("dyld_shared_cache_arm64e").is_file();
    if let Ok(d) = std::env::var("MACLATOR_SYSROOT") {
        if has_cache(std::path::Path::new(&d)) {
            return Some(d);
        }
    }
    let home = std::env::var("HOME").ok()?;
    let cfg = std::path::Path::new(&home).join(".maclator/sysroot");
    if cfg.is_dir() && has_cache(&cfg) {
        return Some(cfg.to_string_lossy().into_owned());
    }
    if let Ok(t) = std::fs::read_to_string(&cfg) {
        let p = std::path::PathBuf::from(t.trim());
        if has_cache(&p) {
            return Some(p.to_string_lossy().into_owned());
        }
    }
    let root = std::path::Path::new(&home).join("maclator-sysroot");
    let mut dirs: Vec<_> = std::fs::read_dir(&root).ok()?.filter_map(|e| e.ok()).map(|e| e.path()).filter(|p| has_cache(p)).collect();
    // Host-major-aware pick: never auto-select a cache newer than the running
    // kernel. A guest userland newer than the host hits unimplemented syscalls and
    // dyld-cache mismatches (observed: SIGSEGV with "nano zone abandoned due to
    // inability to reserve vm space"). Prefer highest same-or-older major; if every
    // candidate is newer, take the least-newer one.
    if let Some(host) = host_macos_major() {
        let majors: Vec<Option<u32>> = dirs.iter().map(|d| sysroot_macos_major(d)).collect();
        if let Some(i) = pick_sysroot_dir(&majors, host) {
            return Some(dirs[i].to_string_lossy().into_owned());
        }
    }
    // Unknown versions: keep previous behaviour (newest build string).
    dirs.sort();
    dirs.pop().map(|p| p.to_string_lossy().into_owned())
}

/// Guess a sysroot dir macOS major: <dir>/sysroot.json "version" (e.g. 14.6.1 -> 14),
/// else the Darwin major in the build dir name ("23G93" -> Darwin 23 -> macOS 14).
fn sysroot_macos_major(dir: &std::path::Path) -> Option<u32> {
    if let Ok(t) = std::fs::read_to_string(dir.join("sysroot.json")) {
        if let Some(i) = t.find("version") {
            let rest = &t[i..];
            if let Some(c) = rest.find(':') {
                let after = &rest[c + 1..];
                if let Some(q) = after.find(0x22u8 as char) {
                    let v = &after[q + 1..];
                    if let Some(e) = v.find(0x22u8 as char) {
                        if let Some(maj) = v[..e].split('.').next().and_then(|x| x.trim().parse::<u32>().ok()) {
                            return Some(maj);
                        }
                    }
                }
            }
        }
    }
    let name = dir.file_name()?.to_str()?;
    let digits: String = name.chars().take_while(|c| c.is_ascii_digit()).collect();
    let darwin: u32 = digits.parse().ok()?;
    if darwin >= 20 { Some(darwin - 9) } else { Some(darwin) }
}

/// Index of the sysroot to auto-select for `host`: highest same-or-older major;
/// if every known candidate is newer, the least-newer one; `None` if no
/// candidate reports a version (caller keeps the historical behaviour).
fn pick_sysroot_dir(majors: &[Option<u32>], host: u32) -> Option<usize> {
    let mut best: Option<(u32, usize)> = None;
    let mut least: Option<(u32, usize)> = None;
    for (i, m) in majors.iter().enumerate() {
        match *m {
            Some(m) if m <= host => { if best.map_or(true, |(bm, _)| m > bm) { best = Some((m, i)); } }
            Some(m) => { if least.map_or(true, |(lm, _)| m < lm) { least = Some((m, i)); } }
            None => {}
        }
    }
    best.or(least).map(|(_, i)| i)
}

/// Running host macOS major (Darwin release major - 9 for Darwin >= 20).
fn host_macos_major() -> Option<u32> {
    let mut u: libc::utsname = unsafe { std::mem::zeroed() };
    if unsafe { libc::uname(&mut u) } != 0 { return None; }
    let rel = unsafe { std::ffi::CStr::from_ptr(u.release.as_ptr()) }.to_string_lossy().into_owned();
    let darwin: u32 = rel.split('.').next()?.parse().ok()?;
    if darwin >= 20 { Some(darwin - 9) } else { Some(darwin) }
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sysroot_pick_prefers_highest_not_newer_than_host() {
        // macOS 13 host with a 13.6 and a 14.6.1 cache: never the newer one.
        assert_eq!(pick_sysroot_dir(&[Some(14), Some(13)], 13), Some(1));
        // highest same-or-older wins among several
        assert_eq!(pick_sysroot_dir(&[Some(12), Some(13), Some(15)], 13), Some(1));
        // all newer: least-newer
        assert_eq!(pick_sysroot_dir(&[Some(15), Some(14)], 13), Some(1));
        // unknown versions never win over a known one, and alone -> None
        assert_eq!(pick_sysroot_dir(&[None, Some(13)], 13), Some(1));
        assert_eq!(pick_sysroot_dir(&[None, None], 13), None);
    }

    #[test]
    fn sysroot_major_from_manifest_or_build_name() {
        let root = std::env::temp_dir().join(format!("maclator-sysroot-major-{}", std::process::id()));
        let with_manifest = root.join("22G120__Mac14,2");
        std::fs::create_dir_all(&with_manifest).unwrap();
        std::fs::write(with_manifest.join("sysroot.json"), r#"{"schema":1,"version":"13.6","build":"22G120"}"#).unwrap();
        assert_eq!(sysroot_macos_major(&with_manifest), Some(13));
        let by_name = root.join("23G93__Mac14,2");
        std::fs::create_dir_all(&by_name).unwrap();
        assert_eq!(sysroot_macos_major(&by_name), Some(14)); // Darwin 23 -> macOS 14
        let unknown = root.join("custom");
        std::fs::create_dir_all(&unknown).unwrap();
        assert_eq!(sysroot_macos_major(&unknown), None);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn overlay_routes_only_existing_component_paths() {
        let root = std::env::temp_dir().join(format!("maclator-overlay-test-{}", std::process::id()));
        let dir = root.join("Library/Developer/PrivateFrameworks/Example.framework");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("Info.plist");
        std::fs::write(&file, b"original package data").unwrap();
        assert_eq!(overlay_path(&root, "/Library/Developer/PrivateFrameworks/Example.framework/Info.plist"), Some(file));
        assert!(overlay_path(&root, "/Library/Developer/PrivateFrameworks/Missing.framework").is_none());
        assert!(overlay_path(&root, "/Library/Developer/PrivateFrameworksOther/Info.plist").is_none());
        assert!(overlay_path(&root, "/Library/Developer/PrivateFrameworks/../../Apple").is_none());
        assert_eq!(overlay_path(&root, "/Library/Developer/PrivateFrameworks/Example.framework/../Example.framework/Info.plist"), Some(dir.join("Info.plist")));
        assert!(normalized_absolute("/../../Library").is_none());
        assert!(overlay_path(&root, "Library/Developer/PrivateFrameworks/Example.framework").is_none());
        std::fs::remove_dir_all(root).unwrap();
    }
}

