//! Minimal Mach-O export-trie lookup for the dyld shared cache.
//! Used to resolve the _objc_msgSend entry for the objc_msgSend fast path.

pub fn find_export(image_start: u64, slide: u64, want: &str) -> Option<u64> {
    unsafe { find_export_inner(image_start, slide, want) }
}

unsafe fn find_export_inner(image_start: u64, slide: u64, want: &str) -> Option<u64> {
    let hdr = image_start as *const u8;
    if std::ptr::read_unaligned(hdr as *const u32) != 0xfeedfacf { return None; }
    let ncmds = std::ptr::read_unaligned(hdr.add(16) as *const u32) as usize;
    if ncmds > 4096 { return None; }
    let mut p = 32usize;
    let mut export_off = 0u64;
    let mut export_size = 0u64;
    let mut segs: Vec<(u64, u64, u64)> = Vec::new();
    for _ in 0..ncmds {
        let cmd = std::ptr::read_unaligned(hdr.add(p) as *const u32);
        let cmdsize = std::ptr::read_unaligned(hdr.add(p + 4) as *const u32) as usize;
        if cmdsize < 8 { break; }
        if cmd == 0x19 {
            // LC_SEGMENT_64: vmaddr +24, fileoff +40, filesize +48
            let vmaddr = std::ptr::read_unaligned(hdr.add(p + 24) as *const u64);
            let fileoff = std::ptr::read_unaligned(hdr.add(p + 40) as *const u64);
            let filesize = std::ptr::read_unaligned(hdr.add(p + 48) as *const u64);
            segs.push((fileoff, filesize, vmaddr));
        } else if cmd == 0x80000033 {
            // LC_DYLD_EXPORTS_TRIE: off +8, size +12 (u32)
            export_off = std::ptr::read_unaligned(hdr.add(p + 8) as *const u32) as u64;
            export_size = std::ptr::read_unaligned(hdr.add(p + 12) as *const u32) as u64;
        } else if cmd == 0x80000022 || cmd == 0x22 {
            // LC_DYLD_INFO[_ONLY]: export_off +40, export_size +44
            export_off = std::ptr::read_unaligned(hdr.add(p + 40) as *const u32) as u64;
            export_size = std::ptr::read_unaligned(hdr.add(p + 44) as *const u32) as u64;
        }
        p += cmdsize;
    }
    if export_off == 0 || export_size == 0 || export_size > 8 << 20 { return None; }
    let mut trie_vm = 0u64;
    for &(fileoff, filesize, vmaddr) in &segs {
        if export_off >= fileoff && export_off < fileoff.saturating_add(filesize) {
            trie_vm = vmaddr.wrapping_add(export_off - fileoff);
            break;
        }
    }
    if trie_vm == 0 { return None; }
    let trie_addr = trie_vm.wrapping_add(slide);
    let trie = std::slice::from_raw_parts(trie_addr as *const u8, export_size as usize);
    let mut prefix = Vec::new();
    visit(trie, 0, &mut prefix, image_start, want, 0)
}

fn uleb(b: &[u8], i: &mut usize) -> Option<u64> {
    let mut result = 0u64;
    let mut shift = 0u32;
    loop {
        let c = *b.get(*i)?;
        *i += 1;
        result |= ((c & 0x7f) as u64) << shift;
        if c & 0x80 == 0 { return Some(result); }
        shift += 7;
        if shift > 63 { return None; }
    }
}

fn visit(trie: &[u8], node: usize, prefix: &mut Vec<u8>, base: u64, want: &str, depth: u32) -> Option<u64> {
    if depth > 64 || node >= trie.len() { return None; }
    let mut i = node;
    let term = uleb(trie, &mut i)? as usize;
    let after_term = i.checked_add(term)?;
    if after_term > trie.len() { return None; }
    if term > 0 {
        let mut j = i;
        let flags = uleb(trie, &mut j)?;
        let kind = flags & 3;
        if kind == 0 {
            let addr = uleb(trie, &mut j)?;
            if prefix.as_slice() == want.as_bytes() {
                return Some(base.wrapping_add(addr));
            }
        }
        // other kinds (thread-local, absolute) are not interesting here
    }
    let mut k = after_term;
    let child_count = *trie.get(k)? as usize;
    k += 1;
    for _ in 0..child_count {
        let start = k;
        while *trie.get(k)? != 0 { k += 1; }
        let edge = &trie[start..k];
        k += 1;
        let off = uleb(trie, &mut k)? as usize;
        prefix.extend_from_slice(edge);
        if let Some(v) = visit(trie, off, prefix, base, want, depth + 1) { return Some(v); }
        prefix.truncate(prefix.len() - edge.len());
    }
    None
}
