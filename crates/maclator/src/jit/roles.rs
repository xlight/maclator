//! Deterministic hot-host instruction role classification for task 1.2.
//!
//! Roles are intentionally structural (mnemonic/operand based) so the same
//! bytes always produce the same counts in JIT translation and AOT builds:
//!   0 fixed:      push/pop/prologue-ish + any instruction using (r14d/r14) budget
//!   1 regcache:   r15-based CPU-state memory access with CREG/vector-cache regs
//!   2 flags:      other r15-based CPU-state memory accesses (NZCV/state)
//!   3 boundary:   non-sequential control flow (jmp/jcc/call/ret/...)
//!   4 guest:      remaining guest-op lowering code
//!   5 other:      invalid/undecodable instructions
//!
//! The sum of roles is always the number decoded; for valid generated host
//! code every instruction lands in exactly one role.

use iced_x86::{Decoder, DecoderOptions, Instruction, Mnemonic, OpKind, Register};

pub const ROLE_NAMES: [&str; 6] = [
    "fixed_prologue_epilogue_budget",
    "register_vector_cache",
    "flags_nzcv",
    "block_boundary_chaining",
    "guest_op_lowering",
    "other_unclassified",
];

fn is_creg(r: Register) -> bool {
    matches!(
        r,
        Register::RBX | Register::EBP | Register::R12 | Register::R13
            | Register::EBX | Register::EBP | Register::R12D | Register::R13D
            | Register::BX | Register::BP | Register::R12W | Register::R13W
    )
}

fn is_vcache(r: Register) -> bool {
    matches!(
        r,
        Register::XMM8
            | Register::XMM9
            | Register::XMM10
            | Register::XMM11
            | Register::XMM12
            | Register::XMM13
            | Register::XMM14
            | Register::XMM15
    )
}

fn is_r14(r: Register) -> bool {
    matches!(r, Register::R14 | Register::R14D | Register::R14W)
}

fn is_r15_mem(i: &Instruction) -> bool {
    matches!(
        i.memory_base(),
        Register::R15 | Register::R15D
    ) || matches!(
        i.memory_index(),
        Register::R15 | Register::R15D
    )
}

fn is_branch(m: Mnemonic) -> bool {
    matches!(
        m,
        Mnemonic::Jmp
            | Mnemonic::Call
            | Mnemonic::Ret
            | Mnemonic::Jo
            | Mnemonic::Jno
            | Mnemonic::Jb
            | Mnemonic::Jae
            | Mnemonic::Je
            | Mnemonic::Jne
            | Mnemonic::Jbe
            | Mnemonic::Ja
            | Mnemonic::Js
            | Mnemonic::Jns
            | Mnemonic::Jp
            | Mnemonic::Jnp
            | Mnemonic::Jl
            | Mnemonic::Jge
            | Mnemonic::Jle
            | Mnemonic::Jg
            | Mnemonic::Jrcxz
            | Mnemonic::Loop
            | Mnemonic::Loope
            | Mnemonic::Loopne
    )
}

fn role_of(i: &Instruction) -> usize {
    if i.is_invalid() {
        return 5;
    }
    let m = i.mnemonic();
    if matches!(
        m,
        Mnemonic::Push
            | Mnemonic::Pop
            | Mnemonic::Pushfq
            | Mnemonic::Popfq
            | Mnemonic::Enter
            | Mnemonic::Leave
    ) {
        return 0;
    }
    let mut r14 = false;
    let mut r15mem = false;
    let mut cache_reg = false;
    for op in 0..i.op_count() {
        match i.op_kind(op) {
            OpKind::Register => {
                let r = i.op_register(op);
                if is_r14(r) {
                    r14 = true;
                }
                if is_creg(r) || is_vcache(r) {
                    cache_reg = true;
                }
            }
            OpKind::Memory => {
                if is_r15_mem(i) {
                    r15mem = true;
                }
            }
            _ => {}
        }
    }
    if r14 {
        return 0;
    }
    if r15mem {
        return if cache_reg { 1 } else { 2 };
    }
    if is_branch(m) {
        return 3;
    }
    4
}

/// Classify all valid instructions in a hot host byte slice.
/// Returns (role_counts, total_decoded_instructions).
pub fn classify_hot(bytes: &[u8]) -> ([u64; 6], u64) {
    let mut dec = Decoder::with_ip(64, bytes, 0, DecoderOptions::NONE);
    let mut roles = [0u64; 6];
    let mut total = 0u64;
    while dec.can_decode() {
        let insn = dec.decode();
        if insn.is_invalid() {
            break;
        }
        roles[role_of(&insn)] += 1;
        total += 1;
    }
    (roles, total)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cpu_offsets_for_gate() {
        use maclator_core::cpu::off;
        eprintln!("OFF X={:#x} PC={:#x} NF={:#x} V={:#x} FPCR={:#x} TPIDR={:#x} BUDGET={:#x} EXIT_REASON={:#x}",
                  off::X, off::PC, off::NF, off::V, off::FPCR, off::TPIDR, off::BUDGET, off::EXIT_REASON);
    }

    #[test]
    fn role_counts_are_deterministic_and_sum_to_total() {
        // push rax; jmp +0; mov rax,[r15+10]; mov rbx,[r15+10]; mov eax,1; ret
        let bytes = [
            0x50u8, 0xe9, 0, 0, 0, 0, 0x49, 0x8b, 0x47, 0x10, 0x49, 0x8b, 0x5f, 0x10,
            0xb8, 1, 0, 0, 0, 0xc3,
        ];
        let (roles, total) = classify_hot(&bytes);
        assert_eq!(total, 6);
        assert_eq!(roles.iter().sum::<u64>(), total);
        assert_eq!(roles, [1, 1, 1, 2, 1, 0]);
        let (again, total2) = classify_hot(&bytes);
        assert_eq!(roles, again);
        assert_eq!(total, total2);
    }
}
