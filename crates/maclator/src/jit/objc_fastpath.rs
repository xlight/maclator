//! objc_msgSend inline method-cache probe (objc-msgsend-fastpath change).
//!
//! Layout verified from the 13.6 / 14.6 sysroot dyld_shared_cache_arm64e:
//!   cmp x0,#0; b.le  -> nil/tagged slow path
//!   cls = [x0] & 0x7ffffffffffff8; autda (PAC identity in maclator)
//!   word = [cls + 0x10]; mask = word>>48; buckets = word & 0xffffffffffff
//!   idx = (u32)sel & (u32)mask; bucket 16B {imp, sel}; circular backward scan
//!   hit: brab -> jump to the imp stored in bucket[0] (PAC identity => raw)
//!   hit path leaves x15=x16=cls (normal objc_msgSend ABI for the IMP).

use iced_x86::code_asm::*;
use maclator_core::cpu::off;
use std::sync::OnceLock;

use crate::jit::switch_registry;
use crate::jit::emit::Unit;

pub const LAYOUT_ISA_MASK: u64 = 0x7ffffffffffff8;
pub const LAYOUT_CACHE_OFF: i32 = 0x10;
pub const LAYOUT_MASK_SHIFT: u32 = 48;

// First 19 instructions of _objc_msgSend (13.6 0x180065800 and 14.6 0x180071000 are
// identical): the full hot path from the entry check to the brab dispatch.
pub const PROLOGUE_WORDS: [u32; 19] = [
    0xf100001f, 0x540003cd, 0xf940000e, 0x927dcdd0, 0xaa0003ea,
    0xf2ed5c2a, 0xdac11950, 0xaa1003ef, 0xf9400a0a, 0xd370fd4b,
    0x9240bd4a, 0x0a0b002c, 0x8b0c114d, 0xa8ff25b1, 0xeb01013f,
    0x54000081, 0xca01014a, 0xca10014a, 0xd71f0e2a,
];

static OBJC_MSGSEND_PC: OnceLock<Option<u64>> = OnceLock::new();

fn xoff(n: u32) -> i32 {
    (off::X + n as usize * 8) as i32
}

// Resolve _objc_msgSend from the mapped shared cache: find libobjc.A.dylib via the
// symbols image table (load_cache_images reads the DSC image array), then walk its
// export trie. The trie address is UNSLID: add cache.slide (13.6: 0x480000000).
fn resolve() -> Option<u64> {
    let slide = { let g = crate::cache::CACHE.lock().unwrap(); g.as_ref()?.slide };
    let (start, _end) = crate::symbols::find_image("libobjc.A.dylib")?;
    crate::jit::export::find_export(start, slide, "_objc_msgSend")
}

pub fn msgsend_pc() -> Option<u64> {
    // Before the guest dyld maps the shared cache (shared_region_map_and_slide_2_np)
    // CACHE is None: do NOT memoize that as a negative result (too early, not a miss).
    if let Some(v) = OBJC_MSGSEND_PC.get() { return *v; }
    if crate::cache::check_np().is_none() { return None; }
    *OBJC_MSGSEND_PC.get_or_init(resolve)
}

pub fn prologue_ok(pc: u64, read: &dyn Fn(u64) -> Option<u32>) -> bool {
    for (i, w) in PROLOGUE_WORDS.iter().enumerate() {
        if read(pc + i as u64 * 4) != Some(*w) { return false; }
    }
    true
}

pub fn should_probe(pc: u64, read: &dyn Fn(u64) -> Option<u32>) -> bool {
    if !switch_registry::enabled("JIT-011") { return false; }
    if crate::jit::verify_mode() { return false; }
    let Some(m) = msgsend_pc() else { return false };
    if pc != m { return false; }
    prologue_ok(pc, read)
}

fn emit_dispatch_target(u: &mut Unit) {
    // Same as E::indirect(false): IBTC fast path, else st PC=target + exit.
    let mut l_miss = u.a.create_label();
    u.a.mov(rcx, rax).unwrap();
    u.a.shr(ecx, 2).unwrap();
    u.a.and(ecx, (crate::jit::IBTC_SIZE - 1) as i32).unwrap();
    u.a.shl(ecx, 4).unwrap();
    u.a.add(rcx, qword_ptr(r15 + off::IBTC)).unwrap();
    u.a.cmp(rax, qword_ptr(rcx)).unwrap();
    u.a.jne(l_miss).unwrap();
    u.a.jmp(qword_ptr(rcx + 8)).unwrap();
    u.a.set_label(&mut l_miss).unwrap();
    u.a.mov(qword_ptr(r15 + off::PC), rax).unwrap();
    u.a.mov(qword_ptr(r15 + off::EXIT_REASON), crate::jit::emit::EXIT_CONTINUE as i32).unwrap();
    u.a.mov(qword_ptr(r15 + off::EXIT_DATA), 0).unwrap();
    let exit = u.exit_label;
    u.a.jmp(exit).unwrap();
}

/// Emit the probe at the top of the Unit (called before emit_block, which then binds
/// the pc label at the fallback continuation).
pub fn emit_probe(u: &mut Unit, pc: u64) {
    let fb = *u.labels.get(&pc).expect("block label");

    // rax = guest x0; if (i64)x0 <= 0 (nil/tagged) -> fallback
    u.a.mov(rax, qword_ptr(r15 + xoff(0))).unwrap();
    u.a.test(rax, rax).unwrap();
    u.a.jle(fb).unwrap();

    // rax = cls = [x0] & isa_mask (autda is identity)
    u.a.mov(rax, qword_ptr(rax)).unwrap();
    u.a.mov(rcx, LAYOUT_ISA_MASK).unwrap();
    u.a.and(rax, rcx).unwrap();

    // rdx = cache word at cls+0x10; r8 = mask = word>>48; r9 = buckets = word & 0xffffffffffff
    u.a.mov(rdx, qword_ptr(rax + LAYOUT_CACHE_OFF)).unwrap();
    u.a.mov(r8, rdx).unwrap();
    u.a.shr(r8, LAYOUT_MASK_SHIFT as i32).unwrap();
    u.a.mov(r9, rdx).unwrap();
    u.a.mov(rcx, 0xffff_ffff_ffffu64).unwrap();
    u.a.and(r9, rcx).unwrap();
    u.a.test(r9, r9).unwrap();
    u.a.jz(fb).unwrap();

    // r10 = selector = guest x1
    u.a.mov(r10, qword_ptr(r15 + xoff(1))).unwrap();

    // r11 = start = buckets + ((u32)sel & (u32)mask) * 16 ; rsi = start
    u.a.mov(ecx, r10d).unwrap();
    u.a.and(ecx, r8d).unwrap();
    u.a.shl(ecx, 4).unwrap();
    u.a.mov(r11, r9).unwrap();
    u.a.add(r11, rcx).unwrap();
    u.a.mov(rsi, r11).unwrap();
    // rdi = top = buckets + mask*16
    u.a.mov(rdi, r8).unwrap();
    u.a.shl(rdi, 4).unwrap();
    u.a.add(rdi, r9).unwrap();

    let mut l1 = u.a.create_label();
    let mut l2 = u.a.create_label();
    let mut hit = u.a.create_label();

    u.a.set_label(&mut l1).unwrap();
    u.a.mov(rdx, qword_ptr(r11 + 8)).unwrap();
    u.a.cmp(rdx, r10).unwrap();
    u.a.je(hit).unwrap();
    u.a.test(rdx, rdx).unwrap();
    u.a.jz(fb).unwrap();
    u.a.sub(r11, 16).unwrap();
    u.a.cmp(r11, r9).unwrap();
    u.a.jae(l1).unwrap();

    // wrap-around: start again at buckets + mask*16 and scan down to the start
    u.a.mov(r11, rdi).unwrap();
    u.a.set_label(&mut l2).unwrap();
    u.a.mov(rdx, qword_ptr(r11 + 8)).unwrap();
    u.a.cmp(rdx, r10).unwrap();
    u.a.je(hit).unwrap();
    u.a.test(rdx, rdx).unwrap();
    u.a.jz(fb).unwrap();
    u.a.sub(r11, 16).unwrap();
    u.a.cmp(r11, rsi).unwrap();
    u.a.ja(l2).unwrap();
    u.a.jmp(fb).unwrap();

    u.a.set_label(&mut hit).unwrap();
    // hit: target = bucket[0] (raw IMP, PAC identity); set guest x15=x16=cls; dispatch
    u.a.mov(qword_ptr(r15 + xoff(15)), rax).unwrap();
    u.a.mov(qword_ptr(r15 + xoff(16)), rax).unwrap();
    u.a.mov(rax, qword_ptr(r11)).unwrap();
    u.a.mov(qword_ptr(r15 + xoff(17)), rax).unwrap();
    emit_dispatch_target(u);
}
