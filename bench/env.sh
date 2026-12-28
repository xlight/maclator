#!/bin/sh
# 采集本机环境指纹（design D2 / tasks 1.1–1.4）。
#
#   bench/env.sh            # 打印 key=value
#
# 只读：不启动、不修改任何东西。取不到的项报 `unknown` 而不是留空——
# 空值会让下游把“没有”误判成“有”。
#
# 兼容 /bin/sh（bash 3.2）：不用数组、不用进程替换、不用 [[。
set -u

# 安装器的家目录（~/.maclator）与 maclator 自己的运行时发现都看 $HOME；
# homeDirectoryForCurrentUser 之类不看 $HOME 的 API 在测试里会拿到真人路径，这里不用。
: "${HOME:=/tmp}"
MACLATOR_BIN=${MACLATOR_BIN:-$HOME/bin/maclator}
AOT_DIR="${MACLATOR_CACHE:-$HOME/Library/Caches/Maclator/aot}"

kv() { printf '%s=%s\n' "$1" "${2:-unknown}"; }

# --- 硬件与系统 ---------------------------------------------------------
# 先赋值再打印：kv 只负责输出，env-id 需要这些值在 shell 变量里。
cpu_model=$(sysctl -n machdep.cpu.brand_string 2>/dev/null)
phys_cores=$(sysctl -n hw.physicalcpu 2>/dev/null)
log_cores=$(sysctl -n hw.logicalcpu 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)
memory_bytes=$(sysctl -n hw.memsize 2>/dev/null)
macos_version=$(sw_vers -productVersion 2>/dev/null)

kv cpu_model     "$cpu_model"
kv phys_cores    "$phys_cores"
kv log_cores     "$log_cores"
kv memory_bytes  "$memory_bytes"
kv macos_version "$macos_version"

# --- maclator -----------------------------------------------------------
maclator=unknown
if [ -f "$MACLATOR_BIN" ]; then
  maclator=$(shasum -a 256 "$MACLATOR_BIN" 2>/dev/null | cut -d' ' -f1)
  [ -n "$maclator" ] || maclator=unknown
  kv maclator_path "$MACLATOR_BIN"
else
  kv maclator_path unknown
fi
kv maclator "$maclator"

# --- AOT 缓存与 TRANSLATOR_VERSION --------------------------------------
# 最新 .aot 文件（按 mtime）用来读 TRANSLATOR_VERSION 与算状态。
newest=$(ls -t "$AOT_DIR"/*.aot 2>/dev/null | head -1)
translator=unknown

if [ -n "$newest" ] && [ -f "$newest" ]; then
  kv aot_state  ok
  kv aot_dir    "$AOT_DIR"
  kv aot_bytes  "$(du -sk "$AOT_DIR" 2>/dev/null | cut -f1)"
  kv aot_files  "$(ls -1 "$AOT_DIR"/*.aot 2>/dev/null | wc -l | tr -d ' ')"
  kv aot_newest "$(basename "$newest")"
  kv aot_mtime  "$(stat -f %m "$newest" 2>/dev/null)"

  # TRANSLATOR_VERSION 写在这里（aot.rs 的 const），不在可执行文件里：
  # MCLAOT04 (v1 32-byte) and MCLAOT05 (v2 64-byte) both carry the version as
  # the little-endian u32 immediately after the 8-byte magic.  This tree emits
  # MCLAOT04 at TRANSLATOR_VERSION 39; newer trees may emit MCLAOT05.
  magic=$(head -c 8 "$newest" 2>/dev/null)
  if [ "$magic" = "MCLAOT04" ] || [ "$magic" = "MCLAOT05" ]; then
    translator=$(od -An -tu4 -j8 -N4 "$newest" 2>/dev/null | tr -d ' ')
    [ -n "$translator" ] || translator=unknown
  fi
else
  kv aot_state  missing
  kv aot_dir    "$AOT_DIR"
  kv aot_bytes  0
  kv aot_files  0
  kv aot_newest unknown
  kv aot_mtime  unknown
fi
kv translator_version "$translator"

# --- 前置条件（tasks 1.5）----------------------------------------------
# 缺 maclator 或 sysroot 时**标出来**，不静默当成“有”。这里只负责报告；
# 真正让 run.sh 非零退出是调用方的事（fingerprint 本身不该因为缺东西就失败）。
prereq_missing=""
[ "$maclator" = unknown ] && prereq_missing="maclator"
if [ -n "${MACLATOR_SYSROOT:-}" ] && [ -f "${MACLATOR_SYSROOT%/}/dyld_shared_cache_arm64e" ]; then
  sysroot_state=ok
elif ls "$HOME"/maclator-sysroot/*/dyld_shared_cache_arm64e >/dev/null 2>&1; then
  sysroot_state=ok
else
  sysroot_state=missing
  [ -n "$prereq_missing" ] && prereq_missing="$prereq_missing,sysroot" || prereq_missing="sysroot"
fi
kv prereq_maclator "$([ "$maclator" = unknown ] && echo missing || echo ok)"
kv prereq_sysroot  "$sysroot_state"
kv prereq_missing  "${prereq_missing:-none}"

# --- env-id -------------------------------------------------------------
# 哪些字段进 env-id：只有“环境属性”——硬件、系统、maclator 二进制。
#
# MUST 排除（否则同一个环境会算出不同 id，基线永远对不上）：
#   - translator_version：可由 maclator 哈希推导；且 AOT 冷启动时会从 unknown 变实际值
#   - aot_state / aot_bytes / aot_files / aot_mtime：都是**运行时状况**，每次跑都可能变
#
# 稳定字符串 = 那 6 项按固定顺序拼接（用 | 分隔，避免字段内容粘连）。
bench_c_hash=$(shasum -a 256 "$HERE/bench.c" 2>/dev/null | cut -c1-12)
env_id=$(printf '%s' "$cpu_model|$phys_cores|$log_cores|$memory_bytes|$macos_version|$maclator|$bench_c_hash" | shasum -a 256 2>/dev/null | cut -c1-12)
[ -n "$env_id" ] || env_id=unknown
kv env_id "$env_id"
