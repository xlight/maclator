//! Emulation of the kernel's shared-region syscalls for the arm64e dyld
//! shared cache.
//!
//! dyld asks the kernel to map the cache (`shared_region_map_and_slide_2_np`)
//! and later asks where it is (`shared_region_check_np`). We perform the
//! mapping ourselves at a fixed address inside our process (so AOT
//! translations of cache code stay valid across runs) and apply the slide
//! info (rebasing; pointer-auth signing is the identity in Maclator).

use crate::hostsys;
use std::sync::{Mutex, OnceLock};

/// Where we place the arm64 shared region (unslid start 0x180000000).
pub const CACHE_BASE: u64 = 0x6_0000_0000;

pub static CACHE: Mutex<Option<MappedCache>> = Mutex::new(None);
static CACHE_PATH: OnceLock<String> = OnceLock::new();

#[derive(Debug, Clone)]
pub struct MappedCache {
    pub base: u64,
    pub slide: u64,
    pub ranges: Vec<(u64, u64)>,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct SharedFileNp {
    fd: i32,
    mappings_count: u32,
    slide: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct MappingSlideNp {
    address: u64,
    size: u64,
    file_offset: u64,
    slide_size: u64,
    slide_start: u64,
    max_prot: u32,
    init_prot: u32,
}

const VM_PROT_ZF: u32 = 0x10;

#[allow(dead_code)]
fn pread_all(fd: i32, buf: &mut [u8], off: u64) -> bool {
    let mut done = 0usize;
    while done < buf.len() {
        let r = unsafe { libc::pread(fd, buf[done..].as_mut_ptr() as *mut _, buf.len() - done, (off + done as u64) as i64) };
        if r <= 0 {
            return false;
        }
        done += r as usize;
    }
    true
}

/// Handle `shared_region_map_and_slide_2_np(files_count, files, mappings_count, mappings)`.
/// Returns 0 or an errno.
pub fn map_and_slide_2(files_count: u32, files: u64, mappings_count: u32, mappings: u64) -> i64 {
    let files: &[SharedFileNp] = unsafe { std::slice::from_raw_parts(files as *const SharedFileNp, files_count as usize) };
    record_cache_path(files);
    let maps: &[MappingSlideNp] = unsafe { std::slice::from_raw_parts(mappings as *const MappingSlideNp, mappings_count as usize) };
    if maps.is_empty() {
        return libc::EINVAL as i64;
    }
    let mut guard = CACHE.lock().unwrap();
    if guard.is_some() {
        return libc::EEXIST as i64;
    }
    let unslid_base = maps[0].address;
    let slide = CACHE_BASE.wrapping_sub(unslid_base);
    let mut ranges = Vec::new();
    let mut mi = 0usize;
    for f in files {
        for _ in 0..f.mappings_count {
            let m = maps[mi];
            mi += 1;
            let addr = m.address.wrapping_add(slide);
            let size = m.size as usize;
            let prot = (m.init_prot & 3) as i32; // never map guest code executable on the host
            unsafe {
                let p = if f.fd < 0 {
                    // Dynamic config data lives in the caller's memory.
                    let p = libc::mmap(addr as *mut _, size, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_ANON | libc::MAP_PRIVATE | libc::MAP_FIXED, -1, 0);
                    if p != libc::MAP_FAILED {
                        std::ptr::copy_nonoverlapping(m.file_offset as *const u8, p as *mut u8, size);
                    }
                    p
                } else if m.max_prot & VM_PROT_ZF != 0 {
                    libc::mmap(addr as *mut _, size, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_ANON | libc::MAP_PRIVATE | libc::MAP_FIXED, -1, 0)
                } else {
                    let wprot = if m.slide_size != 0 { libc::PROT_READ | libc::PROT_WRITE } else { prot.max(libc::PROT_READ) };
                    libc::mmap(addr as *mut _, size, wprot, libc::MAP_PRIVATE | libc::MAP_FIXED, f.fd, m.file_offset as i64)
                };
                if p == libc::MAP_FAILED || p as u64 != addr {
                    eprintln!("maclator: failed to map shared cache region {:#x}+{:#x}: {}", addr, size, std::io::Error::last_os_error());
                    return libc::ENOMEM as i64;
                }
                if m.slide_size == 0 {
                    let final_prot = if prot == 0 { libc::PROT_NONE } else { prot };
                    libc::mprotect(addr as *mut _, size, final_prot);
                }
            }
            ranges.push((addr, m.size));
        }
    }
    // Second pass: apply slide info. It lives in each file's __LINKEDIT
    // mapping (sms_slide_start is an unslid address), mapped above.
    for m in maps.iter() {
        if m.slide_size == 0 {
            continue;
        }
        let addr = m.address.wrapping_add(slide);
        let info = unsafe { std::slice::from_raw_parts(m.slide_start.wrapping_add(slide) as *const u8, m.slide_size as usize) };
        if let Err(e) = unsafe { apply_slide_info(info, addr, m.size, slide, unslid_base) } {
            eprintln!("maclator: slide info: {e}");
            return libc::EINVAL as i64;
        }
        let prot = (m.init_prot & 3) as i32;
        unsafe { libc::mprotect(addr as *mut _, m.size as usize, if prot == 0 { libc::PROT_NONE } else { prot }) };
    }
    if std::env::var_os("MACLATOR_TRACE").is_some() {
        eprintln!("[maclator] mapped arm64 shared cache at {:#x} (slide {:#x}), {} regions", CACHE_BASE, slide, ranges.len());
    }
    let end = ranges.iter().map(|(a, s)| a + s).max().unwrap_or(CACHE_BASE);
    *guard = Some(MappedCache { base: CACHE_BASE, slide, ranges });
    drop(guard);
    let mut uuid = [0u8; 16];
    unsafe { std::ptr::copy_nonoverlapping((CACHE_BASE + 88) as *const u8, uuid.as_mut_ptr(), 16) };
    crate::aot::register_cache(uuid, CACHE_BASE, end);
    // dyld_cache_header.imagesTextOffset / imagesTextCount at 80 / 88;
    // each dyld_cache_image_text_info is 32B (uuid, loadAddress, size, pathOff).
    let h = CACHE_BASE as *const u8;
    let images_off = unsafe { std::ptr::read_unaligned(h.add(136) as *const u64) };
    let images_count = unsafe { std::ptr::read_unaligned(h.add(144) as *const u64) };
    // Per-image AOT registration (bench-dev's shared-cache slice AOT) is not
    // ported: it is tied to the MCLAOT05 cache format and the IR-era aot.rs.
    // The image *table* parsing below (parse_image_table / image_paths) is kept
    // because the dyld-cache shadow decision needs it.
    0
}


/// One `dyld_cache_image_info` entry (32 bytes in the shared cache header).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CacheImageInfo {
    pub address: u64,
    pub mod_time: u64,
    pub inode: u64,
    pub path_file_offset: u32,
    pub pad: u32,
}

pub const DYLD_IMAGES_OFFSET: usize = 448;
pub const DYLD_IMAGES_COUNT: usize = 452;
pub const DYLD_IMAGES_OFFSET_OLD: usize = 24;
pub const DYLD_IMAGES_COUNT_OLD: usize = 28;
pub const DYLD_IMAGE_INFO_SIZE: usize = 32;

/// Parse the dyld cache image table. Prefer the new `imagesOffset/imagesCount`;
/// fall back to the legacy `imagesOffsetOld/imagesCountOld` when the new count is zero.
pub fn parse_image_table(data: &[u8]) -> Option<Vec<CacheImageInfo>> {
    if data.len() < DYLD_IMAGES_COUNT + 4 { return None; }
    let new_off = rd32(data, DYLD_IMAGES_OFFSET) as usize;
    let new_count = rd32(data, DYLD_IMAGES_COUNT) as usize;
    let (off, count) = if new_count != 0 {
        (new_off, new_count)
    } else {
        (rd32(data, DYLD_IMAGES_OFFSET_OLD) as usize, rd32(data, DYLD_IMAGES_COUNT_OLD) as usize)
    };
    if count == 0 { return Some(Vec::new()); }
    if count > 1_000_000 { return None; }
    let bytes = count.checked_mul(DYLD_IMAGE_INFO_SIZE)?;
    let end = off.checked_add(bytes)?;
    if end > data.len() { return None; }
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let p = off + i * DYLD_IMAGE_INFO_SIZE;
        out.push(CacheImageInfo {
            address: rd64(data, p),
            mod_time: rd64(data, p + 8),
            inode: rd64(data, p + 16),
            path_file_offset: rd32(data, p + 24),
            pad: rd32(data, p + 28),
        });
    }
    Some(out)
}

#[cfg(test)]
mod image_table_tests {
    use super::*;
    fn hdr(new_off: u32, new_count: u32, old_off: u32, old_count: u32) -> Vec<u8> {
        let mut b = vec![0u8; 512];
        b[DYLD_IMAGES_OFFSET..DYLD_IMAGES_OFFSET+4].copy_from_slice(&new_off.to_le_bytes());
        b[DYLD_IMAGES_COUNT..DYLD_IMAGES_COUNT+4].copy_from_slice(&new_count.to_le_bytes());
        b[DYLD_IMAGES_OFFSET_OLD..DYLD_IMAGES_OFFSET_OLD+4].copy_from_slice(&old_off.to_le_bytes());
        b[DYLD_IMAGES_COUNT_OLD..DYLD_IMAGES_COUNT_OLD+4].copy_from_slice(&old_count.to_le_bytes());
        b
    }
    fn entry(b: &mut [u8], p: usize, address: u64, path: u32) {
        b[p..p+8].copy_from_slice(&address.to_le_bytes());
        b[p+8..p+16].copy_from_slice(&7u64.to_le_bytes());
        b[p+16..p+24].copy_from_slice(&9u64.to_le_bytes());
        b[p+24..p+28].copy_from_slice(&path.to_le_bytes());
    }
    #[test]
    fn new_fields_are_used() {
        let mut b = hdr(480, 1, 0, 0); entry(&mut b, 480, 0x1000, 123);
        let t = parse_image_table(&b).unwrap();
        assert_eq!(t.len(), 1); assert_eq!(t[0].address, 0x1000); assert_eq!(t[0].path_file_offset, 123);
    }
    #[test]
    fn old_fields_are_fallback_when_new_zero() {
        let mut b = hdr(0, 0, 480, 1); entry(&mut b, 480, 0x2000, 456);
        let t = parse_image_table(&b).unwrap();
        assert_eq!(t.len(), 1); assert_eq!(t[0].address, 0x2000); assert_eq!(t[0].path_file_offset, 456);
    }
    #[test]
    fn both_zero_is_empty() { assert!(parse_image_table(&hdr(0,0,0,0)).unwrap().is_empty()); }
    #[test]
    fn out_of_bounds_is_none() { assert!(parse_image_table(&hdr(500, 2, 0, 0)).is_none()); }
}

/// Read the path of an open file descriptor. Must be called while dyld still has
/// the cache fd open (before closeSplitCacheFiles).
pub fn read_fd_path(fd: i32) -> Option<String> {
    let mut buf = [0i8; 1024];
    let r = unsafe { libc::fcntl(fd, libc::F_GETPATH, buf.as_mut_ptr()) };
    if r != 0 { return None; }
    let bytes: Vec<u8> = buf.iter().take_while(|&&c| c != 0).map(|&c| c as u8).collect();
    String::from_utf8(bytes).ok()
}

fn default_cache_path() -> String {
    crate::paths::cache_dir()
        .map(|d| format!("{d}/dyld_shared_cache_arm64e"))
        .unwrap_or_else(|| "dyld_shared_cache_arm64e".into())
}

fn record_cache_path(files: &[SharedFileNp]) {
    if CACHE_PATH.get().is_some() { return; }
    if let Some(f) = files.iter().find(|f| f.fd >= 0) {
        let _ = CACHE_PATH.set(read_fd_path(f.fd).unwrap_or_else(default_cache_path));
    }
}

/// Path of the mapped dyld shared cache recorded at map time.
pub fn cache_path() -> Option<String> { CACHE_PATH.get().cloned() }

static IMAGE_PATHS: OnceLock<Option<Vec<String>>> = OnceLock::new();

/// Lazy, constant-IO image path set for the mapped cache. Failure is open:
/// any malformed table/window returns `None` (caller treats cache as unavailable).
pub fn image_paths() -> Option<&'static [String]> {
    IMAGE_PATHS.get_or_init(|| cache_path().and_then(|p| image_paths_from_file(&p))).as_deref()
}

fn paths_from_window(table: &[CacheImageInfo], win: &[u8], win_off: u64) -> Option<Vec<String>> {
    if table.is_empty() || win.is_empty() { return None; }
    let mut out = Vec::with_capacity(table.len());
    for e in table {
        let rel = e.path_file_offset as u64;
        if rel < win_off || rel >= win_off + win.len() as u64 { return None; }
        let start = (rel - win_off) as usize;
        let nul = win[start..].iter().position(|&b| b == 0)?;
        if nul == 0 { return None; }
        out.push(String::from_utf8_lossy(&win[start..start + nul]).into_owned());
    }
    Some(out)
}

/// Parse image paths from a cache file without reading the whole 25G cache.
pub fn image_paths_from_file(path: &str) -> Option<Vec<String>> {
    use std::os::unix::io::AsRawFd;
    let f = std::fs::File::open(path).ok()?;
    let fd = f.as_raw_fd();
    let mut hdr = vec![0u8; 512];
    if !pread_all(fd, &mut hdr, 0) { return None; }
    let table = parse_image_table(&hdr)?;
    if table.is_empty() || table.len() > 1_000_000 { return None; }
    let mut min = u64::MAX;
    let mut max = 0u64;
    for e in &table {
        let o = e.path_file_offset as u64;
        if o == 0 { return None; }
        min = min.min(o); max = max.max(o);
    }
    let span = max.saturating_sub(min).saturating_add(4096);
    if span > 1 << 20 { return None; }
    let mut win = vec![0u8; span as usize];
    if !pread_all(fd, &mut win, min) { return None; }
    paths_from_window(&table, &win, min)
}

#[cfg(test)]
mod image_paths_tests {
    use super::*;
    fn fixture(paths: &[u32], entries: usize, truncate: usize, span_huge: bool) -> Vec<u8> {
        let mut b = vec![0u8; 4096];
        let off = 480u32; let count = entries as u32;
        b[448..452].copy_from_slice(&off.to_le_bytes());
        b[452..456].copy_from_slice(&count.to_le_bytes());
        for i in 0..entries {
            let p = 480 + i*32;
            let path_off = paths.get(i).copied().unwrap_or(700);
            b[p+24..p+28].copy_from_slice(&path_off.to_le_bytes());
        }
        let base = if span_huge { 5000u32 } else { 700u32 };
        for (i, &po) in paths.iter().enumerate() {
            let s = b"/System/Library/Frameworks/X.framework/X\0";
            let at = (base as usize) + i*64;
            b[at..at+s.len()].copy_from_slice(s);
            if i < entries { b[480+i*32+24..480+i*32+28].copy_from_slice(&(at as u32).to_le_bytes()); }
        }
        b.truncate(truncate);
        b
    }
    #[test]
    fn normal_table_paths() {
        let b = fixture(&[700, 764], 2, 4096, false);
        let t = parse_image_table(&b).unwrap();
        let got = paths_from_window(&t, &b[700..900], 700).unwrap();
        assert_eq!(got.len(), 2); assert!(got[0].contains("X.framework"));
    }
    #[test]
    fn truncated_header_or_table_is_none() {
        let mut b = fixture(&[700], 1, 4096, false); b.truncate(500);
        assert!(parse_image_table(&b).is_none());
    }
    #[test]
    fn huge_count_rejected() {
        let mut b = vec![0u8; 512]; b[448..452].copy_from_slice(&480u32.to_le_bytes()); b[452..456].copy_from_slice(&2_000_000u32.to_le_bytes());
        assert!(parse_image_table(&b).is_none());
    }
    #[test]
    fn path_offset_outside_window_fails() {
        let b = fixture(&[700], 1, 4096, false);
        let t = parse_image_table(&b).unwrap();
        assert!(paths_from_window(&t, &b[900..950], 900).is_none());
    }
    #[test]
    fn path_without_nul_fails() {
        let b = fixture(&[700], 1, 4096, false);
        let t = parse_image_table(&b).unwrap();
        assert!(paths_from_window(&t, &[b'x'; 10], 700).is_none());
    }
}
pub fn check_np() -> Option<u64> {
    CACHE.lock().unwrap().as_ref().map(|c| c.base)
}

unsafe fn cstr_at(addr: u64, max: usize) -> String {
    let bytes = std::slice::from_raw_parts(addr as *const u8, max);
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(max);
    String::from_utf8_lossy(&bytes[..end]).into_owned()
}

fn rd32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes(b[o..o + 4].try_into().unwrap())
}
fn rd64(b: &[u8], o: usize) -> u64 {
    u64::from_le_bytes(b[o..o + 8].try_into().unwrap())
}

/// Apply dyld cache slide info (v3 or v5) to a mapped region.
unsafe fn apply_slide_info(info: &[u8], region: u64, size: u64, slide: u64, unslid_base: u64) -> Result<(), String> {
    let version = rd32(info, 0);
    match version {
        3 => {
            let page_size = rd32(info, 4) as u64;
            let count = rd32(info, 8) as usize;
            let auth_value_add = rd64(info, 16);
            for i in 0..count {
                let start = u16::from_le_bytes([info[24 + i * 2], info[25 + i * 2]]);
                if start == 0xFFFF {
                    continue;
                }
                let page = region + i as u64 * page_size;
                if page >= region + size {
                    break;
                }
                let mut loc = page + start as u64;
                loop {
                    let raw = std::ptr::read_unaligned(loc as *const u64);
                    let delta = (raw >> 51) & 0x7ff;
                    let auth = raw >> 63 != 0;
                    let v = if auth {
                        (raw & 0xffff_ffff).wrapping_add(auth_value_add).wrapping_add(slide)
                    } else {
                        let v51 = raw & ((1u64 << 51) - 1);
                        let top8 = v51 & 0x0007_F800_0000_0000;
                        let bottom43 = v51 & 0x0000_07FF_FFFF_FFFF;
                        ((top8 << 13) | bottom43).wrapping_add(slide)
                    };
                    std::ptr::write_unaligned(loc as *mut u64, v);
                    if delta == 0 {
                        break;
                    }
                    loc += delta * 8;
                }
            }
            Ok(())
        }
        5 => {
            let page_size = rd32(info, 4) as u64;
            let count = rd32(info, 8) as usize;
            let value_add = rd64(info, 16);
            let _ = unslid_base;
            for i in 0..count {
                let start = u16::from_le_bytes([info[24 + i * 2], info[25 + i * 2]]);
                if start == 0xFFFF {
                    continue;
                }
                let page = region + i as u64 * page_size;
                if page >= region + size {
                    break;
                }
                let mut loc = page + start as u64;
                loop {
                    let raw = std::ptr::read_unaligned(loc as *const u64);
                    let next = (raw >> 52) & 0x7ff;
                    let auth = raw >> 63 != 0;
                    let target = (raw & ((1u64 << 34) - 1)).wrapping_add(value_add).wrapping_add(slide);
                    let v = if auth { target } else { target | (((raw >> 34) & 0xff) << 56) };
                    std::ptr::write_unaligned(loc as *mut u64, v);
                    if next == 0 {
                        break;
                    }
                    loc += next * 8;
                }
            }
            Ok(())
        }
        v => Err(format!("unsupported slide info version {v}")),
    }
}

/// Keep `hostsys` referenced for callers that map via raw syscalls.
#[allow(dead_code)]
fn _unused() {
    let _ = hostsys::CLASS_UNIX;
}

#[cfg(test)]
mod cache_path_tests {
    use super::*;
    use std::os::unix::io::AsRawFd;
    #[test]
    fn fd_path_survives_after_close_and_fallback() {
        let p = std::env::temp_dir().join(format!("mcl-cache-path-{}", std::process::id()));
        std::fs::write(&p, b"x").unwrap();
        let f = std::fs::File::open(&p).unwrap();
        let fd = f.as_raw_fd();
        let got = read_fd_path(fd);
        assert_eq!(got.as_deref(), Some(p.canonicalize().unwrap().to_str().unwrap()));
        let raw_fd = fd;
        drop(f);
        assert!(read_fd_path(raw_fd).is_none(), "closed fd must fail after closeSplitCacheFiles");
        assert!(default_cache_path().contains("dyld_shared_cache_arm64e"));
        let _ = std::fs::remove_file(&p);
    }
}
