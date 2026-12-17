//! JIT optimization switch registry (jit-switch-registry change).
//!
//! Every MACLATOR_JIT_* switch is declared here: stable id (JIT-NNN), env name,
//! kind (bool / numeric / presence / list), default, whether it affects code
//! generation (=> participates in the AOT cache key flags_word), flag bit, desc.
//! --list-jit-switches, aot::flags_word() and bench/check_jit_switch_audit.py derive from here.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SwitchKind {
    // default_on=true: off only when env is exactly 0. default_on=false: on only when exactly 1.
    Bool { default_on: bool },
    Numeric { default: u32 },
    // On whenever the env var exists (even "0"), matching pre-registry semantics.
    Presence,
    // Comma separated class list (default empty).
    List,
}

pub struct JitSwitch {
    pub id: &'static str,
    pub env: &'static str,
    pub kind: SwitchKind,
    pub affects_codegen: bool,
    pub flag_bit: Option<u8>,
    pub desc: &'static str,
}

// The registry. Ids are stable: never reuse or change an allocated id.
pub static JIT_SWITCHES: &[JitSwitch] = &[
    JitSwitch { id: "JIT-001", env: "MACLATOR_JIT_REGISTER_BUDGET", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(5), desc: "keep the chained execution budget in r14 instead of Cpu memory" },
    JitSwitch { id: "JIT-002", env: "MACLATOR_JIT_BUDGET_COLD", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(7), desc: "keep budget-exhaustion exits out of the common block-entry path" },
    JitSwitch { id: "JIT-003", env: "MACLATOR_JIT_FMA", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(1), desc: "native FMA (also requires AVX+FMA on the host CPU)" },
    JitSwitch { id: "JIT-004", env: "MACLATOR_JIT_OPERANDS", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(2), desc: "read non-destructive operands directly from the register cache" },
    JitSwitch { id: "JIT-005", env: "MACLATOR_JIT_CSEL_CHAIN", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(8), desc: "chain consecutive native conditional selects on the producer flags" },
    JitSwitch { id: "JIT-006", env: "MACLATOR_JIT_PACKED_FLAGS", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(11), desc: "write NZCV with two word stores (packed) instead of four byte stores" },
    JitSwitch { id: "JIT-007", env: "MACLATOR_JIT_LOOP_CACHE", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(3), desc: "plan a direct self-loop with pinned register mappings" },
    JitSwitch { id: "JIT-008", env: "MACLATOR_JIT_THRESHOLD", kind: SwitchKind::Numeric { default: 24 }, affects_codegen: false, flag_bit: None, desc: "interpreter executions before a block is JIT-compiled (does not change generated code)" },
    JitSwitch { id: "JIT-009", env: "MACLATOR_JIT_VERIFY", kind: SwitchKind::Presence, affects_codegen: true, flag_bit: Some(13), desc: "verify mode: no internal jumps (presence-only, even =0 means on)" },
    JitSwitch { id: "JIT-010", env: "MACLATOR_JIT_DISABLE", kind: SwitchKind::List, affects_codegen: true, flag_bit: Some(14), desc: "route instruction classes to the interpreter (dpimm/branch/ldst/dpreg/...)" },
    JitSwitch { id: "JIT-011", env: "MACLATOR_JIT_OBJC_FASTPATH", kind: SwitchKind::Bool { default_on: true }, affects_codegen: true, flag_bit: Some(12), desc: "inline objc_msgSend method-cache probe (default on; disable with =0)" },
    JitSwitch { id: "JIT-012", env: "MACLATOR_JIT_INTERP_AFTER_SECS", kind: SwitchKind::Numeric { default: 10 }, affects_codegen: false, flag_bit: None, desc: "alacritty-style hybrid tiering: seconds of eager JIT before switching to interpreter-first" },
];

// Compile-time invariants: unique flag bits (< 32), affects_codegen == flag_bit.is_some(),
// unique ids/env names.
const _: () = {
    let mut seen = 0u32;
    let mut i = 0;
    while i < JIT_SWITCHES.len() {
        let s = &JIT_SWITCHES[i];
        if let Some(b) = s.flag_bit {
            assert!(b < 32);
            assert!(seen & (1u32 << b) == 0);
            seen |= 1u32 << b;
        }
        assert!(s.affects_codegen == s.flag_bit.is_some());
        i += 1;
    }
};

pub fn lookup(id: &str) -> Option<&'static JitSwitch> {
    JIT_SWITCHES.iter().find(|s| s.id == id)
}

fn bool_from_env(v: Option<&str>, default_on: bool) -> bool {
    match v {
        None => default_on,
        Some(x) => { if default_on { x != "0" } else { x == "1" } }
    }
}

pub fn enabled(id: &str) -> bool {
    let s = lookup(id).unwrap_or_else(|| panic!("unknown JIT switch id: {id}"));
    match s.kind {
        SwitchKind::Bool { default_on } => bool_from_env(std::env::var(s.env).ok().as_deref(), default_on),
        SwitchKind::Presence => std::env::var_os(s.env).is_some(),
        _ => panic!("JIT switch {id} is not a boolean switch"),
    }
}

pub fn number(id: &str) -> u32 {
    let s = lookup(id).unwrap_or_else(|| panic!("unknown JIT switch id: {id}"));
    match s.kind {
        SwitchKind::Numeric { default } => std::env::var(s.env).ok().and_then(|v| v.parse().ok()).unwrap_or(default),
        _ => panic!("JIT switch {id} is not a numeric switch"),
    }
}

pub fn list(id: &str) -> String {
    let s = lookup(id).unwrap_or_else(|| panic!("unknown JIT switch id: {id}"));
    match s.kind {
        SwitchKind::List => std::env::var(s.env).unwrap_or_default(),
        _ => panic!("JIT switch {id} is not a list switch"),
    }
}

// The code-generation part of the AOT cache key: one bit per affects_codegen switch.
// Derived from the registry bit assignments. Bits 0 (commpage) and 4 (native_pair_atomic)
// are derived booleans from other subsystems and are ORed in by aot::flags_word.
pub fn codegen_flags() -> u32 {
    let mut w = 0u32;
    for s in JIT_SWITCHES {
        if let Some(b) = s.flag_bit {
            let on = match s.id {
                "JIT-003" => crate::jit::emit::native_fma(),
                "JIT-009" => crate::jit::verify_mode(),
                "JIT-010" => crate::jit::emit::disabled_classes() != 0,
                _ => enabled(s.id),
            };
            if on { w |= 1u32 << b; }
        }
    }
    w
}

fn kind_name(k: SwitchKind) -> &'static str {
    match k {
        SwitchKind::Bool { .. } => "bool",
        SwitchKind::Numeric { .. } => "numeric",
        SwitchKind::Presence => "presence",
        SwitchKind::List => "list",
    }
}

fn default_text(k: SwitchKind) -> String {
    match k {
        SwitchKind::Bool { default_on } => (if default_on { "on" } else { "off" }).to_string(),
        SwitchKind::Numeric { default } => default.to_string(),
        SwitchKind::Presence => "off".to_string(),
        SwitchKind::List => String::new(),
    }
}

pub fn text() -> String {
    let mut out = String::new();
    for s in JIT_SWITCHES {
        out.push_str(&format!(
            "{} {} kind={} default={} affects_codegen={} bit={} — {}\n",
            s.id, s.env, kind_name(s.kind), default_text(s.kind),
            if s.affects_codegen { "yes" } else { "no" },
            match s.flag_bit { Some(b) => b.to_string(), None => "-".to_string() },
            s.desc
        ));
    }
    out
}

fn json_escape(s: &str) -> String {
    let mut o = String::new();
    for c in s.chars() {
        if c == '"' { o.push_str("\\\""); }
        else if c == '\\' { o.push_str("\\\\"); }
        else if c == '\n' { o.push_str("\\n"); }
        else { o.push(c); }
    }
    o
}

pub fn json() -> String {
    let mut out = String::from("[");
    for (i, s) in JIT_SWITCHES.iter().enumerate() {
        if i > 0 { out.push(','); }
        out.push_str(&format!(
            "{{\"id\":\"{}\",\"env\":\"{}\",\"kind\":\"{}\",\"default\":\"{}\",\"affects_codegen\":{},\"flag_bit\":{},\"description\":\"{}\"}}",
            s.id, s.env, kind_name(s.kind), json_escape(&default_text(s.kind)),
            if s.affects_codegen { "true" } else { "false" },
            match s.flag_bit { Some(b) => b.to_string(), None => "null".to_string() },
            json_escape(s.desc)
        ));
    }
    out.push(']');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_is_well_formed() {
        let mut bits = std::collections::HashSet::new();
        let mut ids = std::collections::HashSet::new();
        let mut envs = std::collections::HashSet::new();
        for s in JIT_SWITCHES {
            assert!(s.id.starts_with("JIT-"));
            assert!(ids.insert(s.id));
            assert!(envs.insert(s.env));
            assert_eq!(s.affects_codegen, s.flag_bit.is_some());
            if let Some(b) = s.flag_bit {
                assert!(b < 32);
                assert!(bits.insert(b), "duplicate flag bit {}", b);
            }
        }
    }

    #[test]
    fn bool_env_semantics_preserved() {
        assert!(bool_from_env(None, true));
        assert!(bool_from_env(Some("1"), true));
        assert!(!bool_from_env(Some("0"), true));
        assert!(bool_from_env(Some("false"), true));
        assert!(!bool_from_env(None, false));
        assert!(bool_from_env(Some("1"), false));
        assert!(!bool_from_env(Some("0"), false));
        assert!(!bool_from_env(Some("true"), false));
    }

    #[test]
    fn existing_codegen_switch_bits_match_legacy_flags_word() {
        let pairs = [("JIT-001", 5u8), ("JIT-002", 7), ("JIT-003", 1), ("JIT-004", 2),
                     ("JIT-005", 8), ("JIT-006", 11), ("JIT-007", 3)];
        for (id, bit) in pairs { assert_eq!(lookup(id).unwrap().flag_bit, Some(bit)); }
    }
}
