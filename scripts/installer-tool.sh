#!/bin/bash
# 位于 Maclator Installer 图形界面之下的、可测试的文件操作小工具。
#
# 界面与编排归 Swift/AppKit 所有；凡是碰文件系统、区分架构、或要跟 LaunchServices 打交道的
# 部分都放在这里，以便用测试驱动它，而不是非要点开界面才能验证（design D7）。#
# 每条命令都往 stdout 打 `key=value` 行、往 stderr 打诊断信息，调用方因此可以只解析一路、
# 另一路原样记日志。所有路径按传入值处理（实际用绝对路径），命令没说要动的东西一律不动。
#
#   installer-tool.sh arch <app>                  -> arch / exe / slices
#   installer-tool.sh identity <app>              -> name / display_name / wrapper_id
#   installer-tool.sh sanitize-name <text>        -> name
#   installer-tool.sh sanitize-id <bundle-id>     -> id / wrapper_id
#   installer-tool.sh log-name <app-path>         -> log_name
#   installer-tool.sh assert-inside <path> <dir>  -> inside
#   installer-tool.sh state-dir                   -> dir
#   installer-tool.sh state-init                  -> initialized / state
#   installer-tool.sh state-read                  -> the whole JSON document
#   installer-tool.sh state-list                  -> one bundle id per line
#   installer-tool.sh state-get <id>              -> one entry as JSON
#   installer-tool.sh state-put <id> < entry.json -> stored
#   installer-tool.sh state-del <id>              -> removed
#   installer-tool.sh runtime                     -> sysroot / dyld / shim / bridge / guest_version
#   installer-tool.sh plan <app>                  -> the parsed launch plan (exit 5 if there is none)
#   installer-tool.sh compat-plan <app>           -> compatibility plan JSON (Swift --compat-plan)
#   installer-tool.sh repack-app <app> <out>      -> build Electron-43 downgrade output (needs python3 + runtime)
#   installer-tool.sh badge-state <app>           -> state / detail
#   installer-tool.sh copy-app <src> <dst> [--staging-dir=DIR]  -> copied
#   installer-tool.sh move-app <src> <dst> [--staging-dir=DIR]  -> moved / mode / source-removed
#   installer-tool.sh mount-dmg <dmg>             -> mount
#   installer-tool.sh unmount-dmg <mount>         -> unmounted
#   installer-tool.sh copy-from-dmg <dmg> <dst> [--staging-dir=DIR] -> copied
#   installer-tool.sh unzip-app <zip> <workdir>   -> extracted
#   installer-tool.sh register <bundle>           -> registered / skipped
#   installer-tool.sh unregister <bundle>         -> unregistered / skipped
#
# 成功退出码为 0，报告错误为 1。`arch` 是唯一一个“文件本身没问题也会失败”的命令
# （切片组合无法归类时）。
#
# 兼容性契约：本文件 MUST 能被 macOS 的 /bin/sh（bash 3.2）直接解析执行。
# Swift 侧显式用 /bin/sh 调用它（InstallerTool.run /usr/bin/env 会因用户环境而异，
# 而显式路径是确定的）。因此禁止：进程替换 < <(...) 与 >( ...)、C 风格 for ((;;))、
# 关联数组 declare/local -A。indexed array、local、$(...)、case/[ ]、trap 都可用
# （这台机器的 /bin/sh 是 bash 3.2，已逐条验证过）。加新语法前先跑一遍
# `sh -n` 和 `tests/check_installer_tool.py`。
set -uo pipefail

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'warning: %s\n' "$*" >&2; }

# LaunchServices 命令行工具所在位置。它是调试工具而非公开 API，因此 Swift 安装器优先用
# LSRegisterURL，这里只作兜底（D7）；缺了就退化成"什么都没注册"，因为 /Applications 本来
# 就会被系统扫到。
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

usage() {
  cat >&2 <<'EOF'
usage: installer-tool.sh <command> [args]

commands:
  arch <app>                  print the main executable's architecture class and paths
  identity <app>              print the sanitized wrapper name, display name and bundle id
  sanitize-name <text>        sanitize a string so it is safe as a file name
  sanitize-id <bundle-id>     make a bundle identifier legal, and spell out the wrapper id
  log-name <app-path>         derive a log file base name from a placed bundle's path
  assert-inside <path> <dir>  fail unless <path> stays inside <dir>
  state-dir                   print the managed store directory
  state-init                  create the managed store layout
  state-read                  print the state document
  state-list                  print every installed bundle id
  state-get <id>              print one entry as JSON
  state-put <id>              store a JSON entry read from stdin
  state-del <id>              drop an entry
  runtime                     print the guest userland and GPU bridge it would use
  plan <app>                  print maclator's launch plan for a bundle
  badge-state <app>           judge an app: ready / warning / error / unknown
  version-ge <a> <b>          print ge=yes|no (numeric component comparison)
  badge-refresh <wrapper>     re-render a wrapper icon if its state drifted
  copy-app <src> <dst> [--staging-dir=DIR]        copy a bundle with ditto (refuses to overwrite)
  move-app <src> <dst> [--staging-dir=DIR]        move a bundle (rename on one volume, copy+verify+delete across)
  mount-dmg <dmg>             attach read-only, print the mount point
  unmount-dmg <mount>         detach a mounted image
  copy-from-dmg <dmg> <dst> [--staging-dir=DIR]   mount, copy the app out, unmount again
  unzip-app <zip> <workdir>   expand into a new directory inside <workdir>
  register <bundle>           tell LaunchServices about a bundle
  unregister <bundle>         drop a bundle's LaunchServices registration
EOF
  exit 2
}

# --- 包内检视 --------------------------------------------------------------
# 与 crates/maclator/src/bundle.rs 的 resolve_executable 保持一致：Contents/MacOS 里唯一一个
# 可执行文件胜出，其次是 CFBundleExecutable 指名的那个（只解析 XML plist——二进制 plist 有意
# 不解析），最后是与包同名的那个。出现多个候选一律报错，绝不猜，因为给一个无法解析的包做
# 外壳也起不来（D27）。

# Rust 查的是原始权限位（& 0o111 != 0），不是当前用户能不能执行，所以 root 所有、别人不能跑的
# 0700 二进制照样算可执行。%Lp 是 BSD 的"含文件类型的权限位"。
mode_has_exec_bit() {
  case "$1" in ''|*[!0-7]*) return 1;; esac
  [ $(( (8#$1) & 73 )) -ne 0 ]
}

is_executable_file() {
  [ -f "$1" ] || return 1
  local m
  m=$(stat -f %Lp "$1" 2>/dev/null) || return 1
  mode_has_exec_bit "${m: -3}"
}

bundle_executables() {  # $1 = bundle root
  local dir="$1/Contents/MacOS"
  [ -d "$dir" ] || return 0
  local p
  for p in "$dir"/*; do
    [ -e "$p" ] || continue                 # empty glob
    is_executable_file "$p" && printf '%s\n' "$p"
  done | LC_ALL=C sort
}

# <key>KEY</key> 之后的第一个 <string>，取不到就什么都不返回。文本过一遍 tr，
# 免得二进制 plist 的 NUL 字节让 bash 的命令替换出错。
plist_string_value() {  # $1 = bundle root, $2 = key
  local text
  text=$(tr -d '\000' < "$1/Contents/Info.plist" 2>/dev/null) || return 0
  case "$text" in *"<key>$2</key>"*) ;; *) return 0;; esac
  text=${text#*"<key>$2</key>"}
  case "$text" in *"<string>"*) ;; *) return 0;; esac
  text=${text#*"<string>"}
  case "$text" in *"</string>"*) ;; *) return 0;; esac
  text=${text%%"</string>"*}
  printf '%s' "$text"
}

bundle_stem() {  # "Foo.app" -> "Foo"
  local base=${1##*/}
  printf '%s' "${base%.*}"
}

# 包内图标的**未被系统修饰**的来源：优先真实存在的 .icns，找不到才退回 .app 本身。
#
# 为什么不能直接用 .app：icon-badger 对 .app 走 NSWorkspace.iconForFile:，那个接口会
# 把系统对“本机跑不起来的应用”的修饰（arm64-only 包在 Intel 上的半透明白蒙层）一并
# 渲染进去，于是角标图标天生带着“不可执行”的外观。直接读 .icns 文件则不会。
bundle_icon_source() {  # $1 = bundle root; prints the icon source path
  local root=$1 res="$1/Contents/Resources" declared name
  declared=$(plist_string_value "$root" CFBundleIconFile)
  for name in "$declared" "$declared.icns" AppIcon.icns app.icns icon.icns; do
    [ -n "$name" ] || continue
    [ -f "$res/$name" ] && { printf '%s' "$res/$name"; return 0; }
  done
  printf '%s' "$root"
}

resolve_main_executable() {  # $1 = bundle root; prints the path, or returns 1 with rows on stderr
  local root=$1
  local exes='' line count single    # exes 是换行分隔的列表（sh 3.2 也有，见文件头注释）
  # 不用进程替换 < <(...)：/bin/sh（bash 3.2）在解析期直接报语法错误，
  # 导致整个脚本一行都执行不了。命令替换同样效果，且不改变语义。
  exes=$(bundle_executables "$root")
  count=0; single=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    count=$((count + 1))
    [ -z "$single" ] && single=$line
  done <<EOF
$exes
EOF

  if [ "$count" -eq 1 ]; then
    printf '%s\n' "$single"
    return 0
  fi

  local name
  name=$(plist_string_value "$root" CFBundleExecutable)
  if [ -n "$name" ] && is_executable_file "$root/Contents/MacOS/$name"; then
    printf '%s\n' "$root/Contents/MacOS/$name"
    return 0
  fi

  local stem
  stem=$(bundle_stem "$root")
  if [ -n "$stem" ] && is_executable_file "$root/Contents/MacOS/$stem"; then
    printf '%s\n' "$root/Contents/MacOS/$stem"
    return 0
  fi

  if [ "$count" -eq 0 ]; then
    printf '%s has no executable in Contents/MacOS\n' "$root" >&2
  else
    # Rust builds the candidate list with ", " as the separator.
    local list=''
    local e
    while IFS= read -r e; do
      [ -n "$e" ] || continue
      [ -n "$list" ] && list="$list, "
      list="$list$e"
    done <<EOF
$exes
EOF
    printf '%s has several executables in Contents/MacOS (%s)\n' "$root" "$list" >&2
  fi
  return 1
}

# --- 架构归类 --------------------------------------------------------------
# 一组切片只归三类（D23）。arm64e 算 arm64、x86_64h 算 x86_64，因为宿主不翻译也跑得动这两种；
# 两者都不占的既不是 arm64 也不是 x86_64，直接拒掉而不去猜。

classify_slices() {  # $1 = space-separated slice list
  local has_arm64=no has_x86=no s
  for s in $1; do
    case "$s" in
      arm64|arm64e|arm64_32)  has_arm64=yes;;
      x86_64|x86_64h)         has_x86=yes;;
      '') ;;
      *) warn "unknown slice '$s' is not counted as either architecture";;
    esac
  done
  if [ "$has_arm64" = yes ] && [ "$has_x86" = no ];    then echo arm64-only
  elif [ "$has_arm64" = yes ] && [ "$has_x86" = yes ]; then echo universal
  elif [ "$has_arm64" = no ] && [ "$has_x86" = yes ];  then echo x86_64-only
  else echo unsupported
  fi
}

cmd_arch() {
  [ $# -eq 1 ] || usage
  local app=$1
  local plist="$app/Contents/Info.plist"
  [ -f "$plist" ] || die "not an application bundle: $app"

  local exe
  exe=$(resolve_main_executable "$app") || exit 1

  local slices
  if ! slices=$(lipo -archs "$exe" 2>&1); then
    die "cannot read architectures of $exe: $slices"
  fi

  local arch
  arch=$(classify_slices "$slices")
  [ "$arch" = unsupported ] && die "$exe has no supported slice ($slices)"

  printf 'arch=%s\n'   "$arch"
  printf 'exe=%s\n'    "$exe"
  printf 'slices=%s\n' "$(printf '%s' "$slices" | tr ' ' ',')"
}

# --- 元数据净化 ----------------------------------------------------------
# 外壳的文件名、外壳的 bundle id、日志文件名，三者都来自用户提供的那个包的 Info.plist，
# 也就是不可信输入。直接拼接会出事（实测 CFBundleName="../../tmp/pwned" 能把外壳装到
# /Applications 之外），所以一律先净化再用，并在写入前断言路径没有跑出目标目录（D24）。

byte_len() { printf '%s' "$1" | LC_ALL=C wc -c | tr -d ' '; }

# 按字节截断但不对半切 UTF-8 字符：文件名上限是 255 字节，而外壳还会再加 ".app"，
# 所以这里给 200 字节的预算。
truncate_bytes() {  # $1 文本, $2 最大字节数
  local s=$1 max=$2
  [ "$(byte_len "$s")" -le "$max" ] && { printf '%s' "$s"; return 0; }
  s=$(printf '%s' "$s" | head -c "$max")
  while [ -n "$s" ] && ! printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; do
    s=${s%?}
  done
  printf '%s' "$s"
}

# 文件名净化。读法：先剔掉不能出现在名字里的字符（路径分隔符 / 与控制字符），再去掉首尾的
# '.'、空白与 Finder 的别名标记 '::'，于是结果不可能以 '.' 开头（就产生不了隐藏文件），
# 最后截到安全长度。对比"遇到点开头就直接报错"：净化后照样能把应用装上，且更安全。
sanitize_name() {  # $1 原始名字；可能输出空串，由调用方决定回退
  local s=$1
  s=$(printf '%s' "$s" | tr -d '/:\000-\037\177')
  local before
  while :; do
    before=$s
    case "$s" in
      [[:space:].]*)  s=${s#?} ;;   # 去掉首个点/空白字符
      ::*)            s=${s#::} ;;  # 去掉前导 '::'
    esac
    case "$s" in
      *[[:space:].]) s=${s%?} ;;    # 去掉末个点/空白字符
      *::)           s=${s%::} ;;   # 去掉尾部 '::'
    esac
    [ "$s" = "$before" ] && break
  done
  truncate_bytes "$s" 200
}

# 只看前 8 位十六进制就够用了：它们要区分的是同一台机器上的几个包，而不是防碰撞攻击。
hash8() { printf '%s' "$1" | shasum -a 256 | cut -c1-8; }

# bundle id 只能含 [A-Za-z0-9.-]。非法字符被剔掉后，把原 id 的哈希接上去，
# 这样"两个不同 id 非法后变成同一个"的可能性就被拉开，且结果对同一个输入是确定的。
sanitize_bundle_id() {  # $1 原始 id
  local orig=$1 s
  s=$(printf '%s' "$orig" | LC_ALL=C tr -cd 'A-Za-z0-9.-')
  local before
  while :; do
    before=$s
    case "$s" in
      [.-]*) s=${s#?} ;;
      *[.-]) s=${s%?} ;;
    esac
    [ "$s" = "$before" ] && break
  done
  if [ "$s" != "$orig" ] || [ -z "$s" ]; then
    s=${s:+$s-}$(hash8 "$orig")
  fi
  printf '%s' "$s"
}

# 日志文件基名。故意不拿 bundle id 拼：id 是不可信输入，且同一个 id 可能来自不同包。
# 改用路径的哈希，天然不需要净化，也不会跑出 logs/ 目录。注意必须在应用落到它最终的
# 受管存储路径之后调用，因为哈希的对象就是那个路径（D24）。
log_basename() {  # $1 = 应用包的最终路径
  local real
  real=$(resolve_leaf "$1") || real=$1
  hash8 "$real"
}

# 把"最近的已存在祖先"真实化（解符号链接），再把剩下的路径成分原样接回去。
# 剩下的成分只能是单个文件名（已经净化过，不含 '/'），所以不需要再做词法归一。
resolve_leaf() {  # $1 待解析路径
  local p=$1 rest='' base
  while [ ! -d "$p" ]; do
    rest="/${p##*/}$rest"
    p=$(dirname "$p")
    [ "$p" = '/' ] || [ "$p" = '.' ] && break
  done
  base=$(cd "$p" 2>/dev/null && pwd -P) || return 1
  printf '%s%s' "$base" "$rest"
}

cmd_sanitize_name() {
  [ $# -eq 1 ] || usage
  printf 'name=%s\n' "$(sanitize_name "$1")"
}

cmd_sanitize_id() {
  [ $# -eq 1 ] || usage
  printf 'id=%s\n' "$(sanitize_bundle_id "$1")"
  printf 'wrapper_id=com.maclator.wrapper.%s\n' "$(sanitize_bundle_id "$1")"
}

cmd_log_name() {
  [ $# -eq 1 ] || usage
  printf 'log_name=%s\n' "$(log_basename "$1")"
}

# 写入前必须过这一关：净化解决"名字里带 ../"，这里再校验一次"拼出来的路径真的在目标目录里"。
cmd_assert_inside() {
  [ $# -eq 2 ] || usage
  local target=$1 dir=$2 base_real leaf_real
  base_real=$(cd "$dir" 2>/dev/null && pwd -P) || die "not a directory: $dir"
  leaf_real=$(resolve_leaf "$target") || die "cannot resolve $target"
  if [ "$base_real" = '/' ]; then
    case "$leaf_real" in /*) echo "inside=$base_real"; return 0;; esac
  else
    case "$leaf_real" in "$base_real"/*) echo "inside=$base_real"; return 0;; esac
  fi
  die "$target is outside $dir"
}

# 一次性把一个应用包的三样东西算出来，省得调用方拼错。display_name 优先取 plist 里的
# 展示名（访达会用它），退到包的文件名。
cmd_identity() {
  [ $# -eq 1 ] || usage
  local app=$1
  [ -f "$app/Contents/Info.plist" ] || die "not an application bundle: $app"

  local stem plist_display plist_name bid name display
  stem=$(bundle_stem "$app")
  plist_display=$(plist_string_value "$app" CFBundleDisplayName)
  plist_name=$(plist_string_value "$app" CFBundleName)
  bid=$(plist_string_value "$app" CFBundleIdentifier)
  [ -n "$bid" ] || bid=$stem

  # 外壳文件名沿用用户原来在访达里看到的那个名字（包的文件名），装完图标下的文字就不会变。
  name=$(sanitize_name "$stem")
  # 净化后为空（整名都是分隔符/点）时退回用 bundle id，保证外壳仍有个可用的名字。
  [ -n "$name" ] || name=$(sanitize_name "$bid")
  [ -n "$name" ] || die "cannot derive a usable file name from $app"

  display=$(sanitize_name "${plist_display:-${plist_name:-$stem}}")
  [ -n "$display" ] || display=$name

  printf 'name=%s\n'         "$name"
  printf 'display_name=%s\n' "$display"
  printf 'wrapper_id=com.maclator.wrapper.%s\n' "$(sanitize_bundle_id "$bid")"
}

# --- 状态存储 ----------------------------------------------------------
# state.json 是安装器的唯一真相，但它描述的是磁盘现实，所以写入必须原子、读-改-写必须互斥，
# 损坏时要降级而不是崩掉（D12/D22）。
#
# 只用 macOS 自带的东西：plutil 能直接读写 JSON 的数组下标，因此不需要 jq，也不依赖 python3
# （干净安装的 macOS 不一定有 python3，但 plutil 一定有）。
#
# 退出码约定：0 成功；1 一般错误；3 状态文件损坏或 schema 不认识（调用方据此降级为只读）；
# 4 找不到指定条目。
STATE_SCHEMA=1

state_home() { printf '%s' "${MACLATOR_INSTALLER_HOME:-$HOME/.maclator}"; }
state_file() { printf '%s/state.json' "$(state_home)"; }

state_corrupt() { printf 'error: %s\n' "$*" >&2; exit 3; }

# 用 plutil 自己把文件重写成 JSON，能成功就说明它能被解析。
json_ok() { plutil -convert json -o /dev/null "$1" >/dev/null 2>&1; }

state_ensure() {  # 确保 state.json 存在且可用；不安全时直接以 3 退出
  local f
  f=$(state_file)
  mkdir -p "$(dirname "$f")" || die "cannot create $(dirname "$f")"
  if [ ! -e "$f" ]; then
    printf '{"schema":%s,"apps":[]}' "$STATE_SCHEMA" > "$f" || die "cannot create $f"
    chmod 600 "$f" 2>/dev/null || true
  fi
  json_ok "$f" || state_corrupt "$f is not valid JSON; the list will be read-only"

  local schema
  schema=$(plutil -extract schema raw -o - "$f" 2>/dev/null) || state_corrupt "$f has no schema field; the list will be read-only"
  case "$schema" in
    ''|*[!0-9]*) state_corrupt "$f has an unreadable schema ($schema); the list will be read-only";;
  esac
  [ "$schema" -gt "$STATE_SCHEMA" ] && \
    state_corrupt "$f uses schema $schema, this installer knows $STATE_SCHEMA; update the installer"
  [ "$schema" -lt 1 ] && state_corrupt "$f has an invalid schema ($schema); the list will be read-only"
  printf '%s' "$f"
}

state_count() {  # $1 = 文件；数一下 apps 有多少项
  local i=0
  while plutil -extract "apps.$i" json -o /dev/null "$1" >/dev/null 2>&1; do i=$((i+1)); done
  printf '%s' "$i"
}

state_index_of() {  # $1 = 文件, $2 = bundle_id；找到项号则打印并返回 0
  local n i=0 id
  n=$(state_count "$1")
  while [ "$i" -lt "$n" ]; do
    if id=$(plutil -extract "apps.$i.bundle_id" raw -o - "$1" 2>/dev/null); then
      [ "$id" = "$2" ] && { printf '%s' "$i"; return 0; }
    fi
    i=$((i+1))
  done
  return 1
}

# 互斥用 mkdir：它在 POSIX 上是原子的，而 macOS 没有 flock(1)（D22）。
# 持锁进程死掉留下的目录靠"pid 还活着吗"和"目录龄"回收。
LOCK_HELD=no
lock_path() { printf '%s/.state.lock' "$(state_home)"; }

# 仅用于排查：设了 MACLATOR_LOCK_TRACE 就把进出锁的时刻记下来。
lock_trace() { [ -n "${MACLATOR_LOCK_TRACE:-}" ] && printf '%s %s %s\n' "$1" "${BASHPID:-$$}" "$(date +%s.%N)" >> "$MACLATOR_LOCK_TRACE"; return 0; }

lock_acquire() {
  local d pid age tries=0 max now
  d=$(lock_path)
  max=${MACLATOR_LOCK_TRIES:-400}   # 400 x 0.05s = 20s：足够装完一个应用的间隙，也不会无限等
  while :; do
    if mkdir "$d" 2>/dev/null; then
      # 目录刚建好。pid 写不进去说明它在这几微秒里被别人回收掉了，
      # 那就回去重试，绝不能在没有锁的情况下进临界区。
      if printf '%s\n' "${BASHPID:-$$}" > "$d/pid" 2>/dev/null; then
        LOCK_HELD=yes
        lock_trace IN
        return 0
      fi
      continue
    fi

    pid=$(cat "$d/pid" 2>/dev/null || true)
    now=$(date +%s)
    age=$(( now - $(stat -f %m "$d" 2>/dev/null || echo "$now") ))

    # 回收死锁。致命细节：pid 是在锁还属于上一个持有者时读到的，而读完到
    # kill -0 之间锁可能已经被交接给别人。无条件根据"pid 已死"就删，会把别人
    # 刚拿到的锁拔掉，两个进程同时进临界区，state 就丢更新了。
    # 所以只回收“已经放了一会儿”的锁：刚建出来的锁不可能是死锁。
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      if [ "$age" -ge 2 ]; then
        rm -rf "$d" 2>/dev/null || true
        continue
      fi
    elif [ -z "$pid" ]; then
      if [ "$age" -ge 10 ]; then
        rm -rf "$d" 2>/dev/null || true   # 建了目录但一直没写 pid
        continue
      fi
    fi

    tries=$((tries+1))
    [ "$tries" -ge "$max" ] && die "another installer is updating the state; try again"
    sleep 0.05
  done
}

lock_release() {
  [ "$LOCK_HELD" = yes ] || return 0
  lock_trace OUT
  rm -rf "$(lock_path)" 2>/dev/null || true
  LOCK_HELD=no
}

cmd_state_dir() {
  [ $# -eq 0 ] || usage
  printf 'dir=%s\n' "$(state_home)"
}

cmd_state_init() {
  [ $# -eq 0 ] || usage
  local home f
  home=$(state_home)
  mkdir -p "$home/apps" "$home/logs" || die "cannot create $home"
  f=$(state_ensure) || exit $?
  printf 'initialized=%s\n' "$home"
  printf 'state=%s\n' "$f"
}

cmd_state_read() {
  [ $# -eq 0 ] || usage
  local f
  f=$(state_ensure) || exit $?
  plutil -convert json -o - "$f" 2>/dev/null || state_corrupt "cannot render $f as JSON"
  echo
}

cmd_state_list() {
  [ $# -eq 0 ] || usage
  local f n i=0 id
  f=$(state_ensure) || exit $?
  n=$(state_count "$f")
  while [ "$i" -lt "$n" ]; do
    plutil -extract "apps.$i.bundle_id" raw -o - "$f" 2>/dev/null || true
    i=$((i+1))
  done
}

cmd_state_get() {
  [ $# -eq 1 ] || usage
  local f idx
  f=$(state_ensure) || exit $?
  idx=$(state_index_of "$f" "$1") || { printf 'error: no entry for %s\n' "$1" >&2; exit 4; }
  plutil -extract "apps.$idx" json -o - "$f" 2>/dev/null || die "cannot read apps.$idx"
  echo
}

# 写入一条记录（按 bundle_id 覆盖或新增）。记录本身从 stdin 读一个 JSON 对象。
cmd_state_put() {
  [ $# -eq 1 ] || usage
  local id=$1 json entry f tmp n got kept i eid e
  json=$(cat)
  [ -n "$json" ] || die "state-put needs a JSON object on stdin"

  f=$(state_ensure) || exit $?
  lock_acquire
  trap lock_release EXIT INT TERM

  entry=$(mktemp "$f.entry.XXXXXX") || { lock_release; die "cannot create a temp file next to $f"; }
  printf '%s' "$json" > "$entry" || { rm -f "$entry"; lock_release; die "cannot write $entry"; }
  # 先验证再落地：这里同时验了"是不是 JSON"和"bundle_id 对不对得上"。
  if ! got=$(plutil -extract bundle_id raw -o - "$entry" 2>/dev/null); then
    rm -f "$entry"; lock_release; die "the pending entry is not a JSON object with a bundle_id"
  fi
  if [ "$got" != "$id" ]; then
    rm -f "$entry"; lock_release; die "entry bundle_id ($got) does not match $id"
  fi

  tmp=$(mktemp "$f.tmp.XXXXXX") || { rm -f "$entry"; lock_release; die "cannot create a temp file next to $f"; }
  cp "$f" "$tmp" || { rm -f "$entry" "$tmp"; lock_release; die "cannot copy the state file"; }

  # 整表重写，**不能**用 plutil -replace apps.$idx：实测那个写法对 JSON 文件不是替换，
  # 而是把新元素插到数组最前面（旧元素整体后移）。结果是同一个 bundle_id 反复 put
  # 会堆出多条记录，且 state-get 拿到的是最旧那条。改成把同 id 以外的 entry 原样取出，
  # 拼上新的，再整体替换 apps（替换整个键而不是数组下标，行为才是“覆盖”）。
  n=$(state_count "$tmp")
  kept=''; i=0
  while [ "$i" -lt "$n" ]; do
    eid=$(plutil -extract "apps.$i.bundle_id" raw -o - "$tmp" 2>/dev/null) || eid=''
    if [ "$eid" != "$id" ]; then
      e=$(plutil -extract "apps.$i" json -o - "$tmp" 2>/dev/null) && {
        if [ -n "$kept" ]; then kept="$kept,$e"; else kept="$e"; fi
      }
    fi
    i=$((i + 1))
  done
  [ -n "$kept" ] && kept="$kept,"
  plutil -replace apps -json "[$kept$json]" "$tmp" >/dev/null 2>&1 || {
    rm -f "$entry" "$tmp"; lock_release; die "cannot rewrite the apps array"; }
  rm -f "$entry"

  # 先校验临时文件，再 rename：rename 是原子的，所以不会出现半个 JSON（D12）。
  json_ok "$tmp" || { rm -f "$tmp"; lock_release; die "the updated state is not valid JSON"; }
  mv -f "$tmp" "$f" || { rm -f "$tmp"; lock_release; die "cannot replace $f"; }
  chmod 600 "$f" 2>/dev/null || true

  lock_release
  trap - EXIT INT TERM
  printf 'stored=%s\n' "$id"
}

cmd_state_del() {
  [ $# -eq 1 ] || usage
  local id=$1 f tmp idx
  f=$(state_ensure) || exit $?
  lock_acquire
  trap lock_release EXIT INT TERM

  tmp=$(mktemp "$f.tmp.XXXXXX") || { lock_release; die "cannot create a temp file next to $f"; }
  cp "$f" "$tmp" || { lock_release; die "cannot copy the state file"; }
  if ! idx=$(state_index_of "$tmp" "$id"); then
    rm -f "$tmp"; lock_release; trap - EXIT INT TERM
    printf 'error: no entry for %s\n' "$id" >&2; exit 4
  fi
  plutil -remove "apps.$idx" "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; lock_release; die "cannot remove apps.$idx"; }
  json_ok "$tmp" || { rm -f "$tmp"; lock_release; die "the updated state is not valid JSON"; }
  mv -f "$tmp" "$f" || { rm -f "$tmp"; lock_release; die "cannot replace $f"; }

  lock_release
  trap - EXIT INT TERM
  printf 'removed=%s\n' "$id"
}

# --- 生效运行时 -----------------------------------------------------------
# 外壳必须把"用哪套 guest 用户态"钉住（D17），所以安装器要解析出 maclator 实际会用的那个
# sysroot 与 dyld。规则必须与 crates/maclator 逐字一致，否则角标说"就绪"而应用其实起不来。
#
# 注意这里刻意用 $HOME 而不是 MACLATOR_INSTALLER_HOME：maclator 自己看的是 $HOME/.maclator。
maclator_bin() { printf '%s' "${MACLATOR_BIN:-$HOME/bin/maclator}"; }

discover_sysroot() {  # 与 paths::discover_sysroot 同序；找不到就什么都不输出
  local home=${HOME:-} cand p

  if [ -n "${MACLATOR_SYSROOT:-}" ] && [ -f "$MACLATOR_SYSROOT/dyld_shared_cache_arm64e" ]; then
    printf '%s' "$MACLATOR_SYSROOT"; return 0
  fi
  [ -n "$home" ] || return 0

  cand="$home/.maclator/sysroot"
  if [ -d "$cand" ] && [ -f "$cand/dyld_shared_cache_arm64e" ]; then
    printf '%s' "$cand"; return 0
  fi
  if [ -f "$cand" ]; then                    # 也可以是一个写着路径的文本文件
    p=$(tr -d '\n' < "$cand" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    if [ -n "$p" ] && [ -f "$p/dyld_shared_cache_arm64e" ]; then
      printf '%s' "$p"; return 0
    fi
  fi

  # 多个候选时取排序后最后一个（maclator 是 dirs.sort(); dirs.pop()，不是按版本新旧）
  p=$(for d in "$home/maclator-sysroot"/*/; do
        [ -f "${d}dyld_shared_cache_arm64e" ] && printf '%s\n' "${d%/}"
      done | LC_ALL=C sort | tail -1)
  [ -n "$p" ] && printf '%s' "$p"
  return 0
}

# 与 gpu::search_dirs 同序：$MACLATOR_GPU_DIR → maclator 所在目录 → 其 gpu/ → ~/.maclator/gpu
gpu_dirs() {
  local home=${HOME:-} bin
  [ -n "${MACLATOR_GPU_DIR:-}" ] && printf '%s\n' "$MACLATOR_GPU_DIR"
  bin=$(maclator_bin)
  printf '%s\n' "$(dirname "$bin")" "$(dirname "$bin")/gpu"
  [ -n "$home" ] && printf '%s\n' "$home/.maclator/gpu"
  return 0
}

find_gpu_lib() {  # $1 = 库名；打印第一个命中的路径
  local d
  gpu_dirs | while IFS= read -r d; do
    [ -n "$d" ] && [ -f "$d/$1" ] && { printf '%s' "$d/$1"; exit 0; }
  done
}

# sysroot 里那份 dyld 是 fetch-sysroot.sh 在宿主与 guest 大版本不一致时抽出来的；
# 没有就用宿主自己的（同大版本时它是兼容的）。
effective_dyld() {  # $1 = sysroot（可为空）
  if [ -n "$1" ] && [ -f "$1/dyld" ]; then printf '%s' "$1/dyld"; else printf '/usr/lib/dyld'; fi
}

cmd_runtime() {
  [ $# -eq 0 ] || usage
  local sysroot dyld shim bridge version build
  sysroot=$(discover_sysroot)
  dyld=$(effective_dyld "$sysroot")

  shim=missing
  [ -n "$(find_gpu_lib libmclmetal.dylib)" ] && shim=ok
  # 必须单独查 bridge：只有 shim 时 maclator 的计划输出照样显示"已启用桥"，但 Metal 不可用（D21）
  bridge=missing
  [ -n "$(find_gpu_lib libmclbridge.dylib)" ] && bridge=ok

  version=''; build=''
  if [ -n "$sysroot" ] && [ -f "$sysroot/sysroot.json" ]; then
    json_ok "$sysroot/sysroot.json" && {
      version=$(plutil -extract version raw -o - "$sysroot/sysroot.json" 2>/dev/null || true)
      build=$(plutil -extract build raw -o - "$sysroot/sysroot.json" 2>/dev/null || true)
    }
  fi

  printf 'sysroot=%s\n'       "$sysroot"
  printf 'dyld=%s\n'          "$dyld"
  printf 'shim=%s\n'          "$shim"
  printf 'bridge=%s\n'        "$bridge"
  printf 'guest_version=%s\n' "$version"
  printf 'guest_build=%s\n'   "$build"
  printf 'maclator=%s\n'      "$(maclator_bin)"
}

# --- 启动计划与角标状态 ---------------------------------------------------
# 角标必须说真话（D5）："就绪"必须真的能跑起来。maculator 的 --dry-run 给了一份计划，
# 但它有两个坑（D27）：
#   1. 包内解析不出主可执行文件时，它以 1 退出且**根本不输出计划** —— 这不是"桥缺失"，
#      是"无法判定"；
#   2. shim= 只报注入用的 shim，bridge 缺失时它照样说桥已启用（D21），所以 bridge 要
#      安装器自己查。
#
# MACLATOR_PLAN_FIXTURE 是给测试用的接缝：指向一个装有计划文本的文件就不去跑 maclator。

PLAN_KEYS="target gpu source reason shim argv"

# 把一段 stderr 文本解析成 plan。只有六个键全部齐了才算成功 —— 半个计划比没有更危险。
# 不用关联数组：macOS 自带的是 bash 3.2，没有 local -A。
parse_plan() {  # stdin = 计划所在文本；成功时打印 key=value，失败返回 1
  local line key val
  local v_target='' v_gpu='' v_source='' v_reason='' v_shim='' v_argv='' v_argv_set=''
  while IFS= read -r line; do
    key=${line%%=*}
    case "$key" in target|gpu|source|reason|shim|argv) ;; *) continue;; esac
    val=${line#*=}
    case "$key" in
      target) v_target=$val ;;
      gpu)    v_gpu=$val ;;
      source) v_source=$val ;;
      reason) v_reason=$val ;;
      shim)   v_shim=$val ;;
      argv)   v_argv=$val; v_argv_set=1 ;;   # 空值也算出现，argv 本来就常为空
    esac
  done
  [ -n "$v_target" ] && [ -n "$v_gpu" ] && [ -n "$v_source" ] && \
    [ -n "$v_reason" ] && [ -n "$v_shim" ] && [ -n "$v_argv_set" ] || return 1
  printf 'target=%s\n' "$v_target"
  printf 'gpu=%s\n'    "$v_gpu"
  printf 'source=%s\n' "$v_source"
  printf 'reason=%s\n' "$v_reason"
  printf 'shim=%s\n'   "$v_shim"
  printf 'argv=%s\n'   "$v_argv"
}

plan_text() {  # $1 = app；输出计划文本（stderr）
  if [ -n "${MACLATOR_PLAN_FIXTURE:-}" ]; then
    cat "$MACLATOR_PLAN_FIXTURE" 2>/dev/null
    return 0
  fi
  local bin
  bin=$(maclator_bin)
  [ -x "$bin" ] || return 1
  "$bin" --dry-run "$1" 2>&1 >/dev/null
}

cmd_plan() {
  [ $# -eq 1 ] || usage
  local text parsed
  text=$(plan_text "$1") || die "cannot run maclator (looked for $(maclator_bin))"
  if ! parsed=$(printf '%s\n' "$text" | parse_plan); then
    printf 'plan=missing\n'
    # 把 maculator 自己的抱怨转给调用方，它比"无法判定"有用得多
    printf '%s\n' "$text" | grep -v '^[a-z]*=' | sed 's/^/detail=/' | head -3
    exit 5
  fi
  printf 'plan=ok\n%s\n' "$parsed"
}

plan_field() {  # $1 = 已解析的 plan 文本, $2 = 键
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1
}

# 版本比大小：把 13.6 / 14.0.1 拆成数字逐段比。字符串比较会把 9.0 当成大于 14.0。
# 不用 C 风格 for (( ; ; ))：/bin/sh（bash 3.2）解析不了，见文件头注释。
# 不用 set -- 切分：会覆盖 $1/$2 本身。逐段用 cut 取，简单且不会改参数。
version_ge() {  # $1 >= $2 ?
  local v1=$1 v2=$2
  local i=1 x y
  while :; do
    x=$(printf '%s' "$v1" | cut -d. -f"$i" 2>/dev/null)
    y=$(printf '%s' "$v2" | cut -d. -f"$i" 2>/dev/null)
    [ -z "$x$y" ] && return 0    # 两边都没了 -> 相等
    case "$x" in ''|*[!0-9]*) x=0;; esac
    case "$y" in ''|*[!0-9]*) y=0;; esac
    [ "$x" -gt "$y" ] && return 0
    [ "$x" -lt "$y" ] && return 1
    i=$((i + 1))
    [ "$i" -gt 50 ] && return 0  # 解析上限，防止怪输入死循环
  done
}

# 把一个应用判成 ready / warning / error / unknown。
#   error   : 应用要求的 guest 版本高于手上这份 —— 肯定跑不起来
#   warning : 桥不全（会退回软件渲染）或 sysroot 不在
#   unknown : maculator 根本没给出计划（包解析不了、maclator 不在）
cmd_badge_state() {
  [ $# -eq 1 ] || usage
  local app=$1 text parsed reason shim sysroot shim_state bridge_state
  local need guest state detail

  sysroot=$(discover_sysroot)
  text=$(plan_text "$app") || {
    printf 'state=unknown\n'; printf 'detail=maclator not found or not executable\n'; return 0
  }
  if ! parsed=$(printf '%s\n' "$text" | parse_plan); then
    printf 'state=unknown\n'
    printf 'detail=maclator could not resolve this bundle\n'
    return 0
  fi

  reason=$(plan_field "$parsed" reason)
  shim=$(plan_field "$parsed" shim)

  # shim= 只会说 shim；bridge 必须自己查，否则只装了 shim 时会误报"就绪"（D21）
  if [ "$shim" = none ]; then shim_state=missing; else shim_state=ok; fi
  if [ -n "$(find_gpu_lib libmclbridge.dylib)" ]; then bridge_state=ok; else bridge_state=missing; fi

  # 先看版本：跑不起来是最高的优先级，比"能跑但没 GPU"严重。
  need=$(plist_string_value "$app" LSMinimumSystemVersion)
  if [ -n "$need" ] && [ -n "$sysroot" ] && [ -f "$sysroot/sysroot.json" ]; then
    guest=$(plutil -extract version raw -o - "$sysroot/sysroot.json" 2>/dev/null || true)
    if [ -n "$guest" ] && ! version_ge "$guest" "$need"; then
      printf 'state=error\n'
      printf 'detail=needs macOS %s, guest is %s\n' "$need" "$guest"
      printf 'need=%s\nguest=%s\n' "$need" "$guest"
      return 0
    fi
  fi

  if [ -z "$sysroot" ]; then
    printf 'state=warning\n'; printf 'detail=no guest userland (sysroot) found\n'; return 0
  fi

  case "$reason" in
    chromium-family)
      if [ "$shim_state" = ok ] && [ "$bridge_state" = ok ]; then
        printf 'state=ready\n'; printf 'detail=metal bridge ready\n'
      else
        printf 'state=warning\n'
        printf 'detail=bridge incomplete (shim=%s bridge=%s); software rendering\n' "$shim_state" "$bridge_state"
      fi
      ;;
    not-chromium)
      # 不是 Chromium 家族就不需要桥，这是正常状态，不算异常（D21）
      printf 'state=ready\n'; printf 'detail=no bridge needed\n'
      ;;
    bridge-missing)
      printf 'state=warning\n'; printf 'detail=bridge library not found; software rendering\n'
      ;;
    *)
      printf 'state=unknown\n'; printf 'detail=unexpected plan reason: %s\n' "$reason"
      ;;
  esac
}

# 版本比较单独开放一个命令，因为测试需要断言它（字符串比较会把 9.0 当成大于 14.0）。
cmd_version_ge() {
  [ $# -eq 2 ] || usage
  if version_ge "$1" "$2"; then printf 'ge=yes\n'; else printf 'ge=no\n'; fi
}

# 角标是烤在 .icns 里的，所以装完之后状态变了（用户后来才装上 sysroot 或 Metal 桥）图标
# 就会说谎（D5）。这里把“重算 -> 比对 -> 重绘”三步做成一个命令，供安装器每次打开时逐个调。
#
# 只改外壳的图标，不动受管存储里的原包，也不动 state 里除 badge_state 以外的字段。
cmd_badge_refresh() {
  [ $# -eq 1 ] || usage
  local wrapper=$1 entry recorded current target id

  [ -f "$wrapper/Contents/Info.plist" ] || die "not an application bundle: $wrapper"

  # 要点很重要：角标描述的是**原应用**（能不能跑、桥全不全），不是外壳自己。
  # 拿外壳去跑 --dry-run 毫无意义：它是个 x86_64 小启动器，只会得到“不是 arm64”。
  target=$(plist_string_value "$wrapper" MaclatorTargetApp)
  if [ -z "$target" ] || [ ! -f "$target/Contents/Info.plist" ]; then
    printf 'changed=no\nstate=unknown\ndetail=the recorded target app is missing\n'
    return 0
  fi

  current=$(cmd_badge_state "$target" | sed -n 's/^state=//p' | head -1)
  [ -n "$current" ] || current=unknown

  # 记录是按原应用的 bundle_id 存的，外壳里带着一份副本。
  id=$(plist_string_value "$wrapper" MaclatorTargetBundleId)
  recorded=''
  if [ -n "$id" ] && entry=$(cmd_state_get "$id" 2>/dev/null); then
    recorded=$(printf '%s' "$entry" | plutil -extract badge_state raw -o - - 2>/dev/null || true)
  fi

  if [ "$current" = "$recorded" ]; then
    printf 'changed=no\nstate=%s\n' "$current"
    return 0
  fi

  icns="$wrapper/Contents/Resources/icon.icns"
  local src
  # 图标源优先取包内 .icns：直接传 .app 会让 NSWorkspace 把“本机跑不起来”的半透明蒙层
  # 一起渲染进去，角标图标就天生带着“不可执行”的外观（实测 DeepSeek Harness）。
  src=$(bundle_icon_source "$target")
  # 先在临时目录里渲染，成功了再原子换上去；render-icon.sh 不接受已存在的目标。
  local stage
  stage=$(mktemp -d "${TMPDIR:-/tmp}/maclator-icon.XXXXXX") || {
    printf 'changed=no\nstate=%s\ndetail=cannot create a temp directory\n' "$current"; return 0; }
  if ! "$(dirname "$0")/render-icon.sh" "$stage/icon.icns" "$current" "$src" >/dev/null 2>&1; then
    rm -rf "$stage"
    printf 'changed=no\nstate=%s\ndetail=could not render the new icon\nicon_source=%s\n' "$current" "$src"
    return 0
  fi
  if ! mv -f "$stage/icon.icns" "$icns"; then
    rm -rf "$stage"
    printf 'changed=no\nstate=%s\ndetail=could not replace the icon\nicon_source=%s\n' "$current" "$src"
    return 0
  fi
  rm -rf "$stage"

  # state 里的 badge_state 同步更新，否则下次打开还会重绘。
  if [ -n "$id" ] && entry=$(cmd_state_get "$id" 2>/dev/null); then
    local updated
    updated=$(printf '%s' "$entry" | plutil -replace badge_state -string "$current" -o - - 2>/dev/null || true)
    if [ -n "$updated" ]; then
      printf '%s' "$updated" | cmd_state_put "$id" >/dev/null 2>&1 || true
    fi
  fi

  # 改包内容必须重签，否则 CodeResources 封印对不上，系统可能拒绝启动。
  # 失败语义：图标**已经换掉了**，不能报 changed=no——那会把「签名坏了」说成「什么都没发生」。
  local resign_detail=""
  if ! codesign -f -s - "$wrapper" >/dev/null 2>&1; then
    resign_detail="could not re-sign the wrapper"
  fi

  # 换完图标要刷 LaunchServices，否则 Finder/Dock 可能继续显示旧的。
  # 正常输出 registered=<path>，让调用方（安装器）能看到刷没刷成功。
  cmd_register "$wrapper" || true

  printf 'changed=yes\nstate=%s\nprevious=%s\n' "$current" "${recorded:-none}"
  [ -n "$resign_detail" ] && printf 'detail=%s\n' "$resign_detail"
  printf 'icon_source=%s\n' "$src"
}

# --- 复制 / 移动 ------------------------------------------------------------
# 用 ditto 而不是 cp -R：cp -R 会丢掉 com.apple.quarantine 与扩展属性，而 ditto 默认就保留
# 资源叉、HFS 元数据、扩展属性、ACL 与 quarantine（--norsrc 才关掉），所以"移动装"与"复制装"
# 拿到的应用是一致的（D7）。

# --- 搬运与暂存 --------------------------------------------------------------
# 有 --staging-dir 时：先搬到暂存目录，成功后再 rename 到最终路径。中断只会在暂存目录里
# 留下一个 .staging-* 目录，最终路径上不会出现半成品。暂存与最终路径同卷时 mv 是 rename
# （原子的）；不同卷时 mv 退化成拷贝+删除，此时由调用方的“写前记录”兼底。

STAGING_DIR=''
SRC=''
DST=''

# 解析 <src> <dst> [--staging-dir=DIR]（选项可以出现在任意位置）。
parse_src_dst() {
  SRC=''; DST=''; STAGING_DIR=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --staging-dir=*) STAGING_DIR=${1#--staging-dir=} ; shift ;;
      --*) die "unknown option: $1" ;;
      *) if [ -z "$SRC" ]; then SRC=$1
         elif [ -z "$DST" ]; then DST=$1
         else die "too many arguments: $1"; fi
         shift ;;
    esac
  done
  [ -n "$SRC" ] && [ -n "$DST" ]
}

# 把 $1 搬到 $2；其余参数是“怎么搬”（例如 ditto）。有 STAGING_DIR 时走暂存。
move_via_staging() {
  local src=$1 dst=$2; shift 2
  mkdir -p "$(dirname "$dst")" || return 1
  if [ -z "$STAGING_DIR" ]; then
    "$@" "$src" "$dst"
    return
  fi
  local stage leaf
  mkdir -p "$STAGING_DIR" || return 1
  stage="$STAGING_DIR/.staging-$$-$(date +%s)"
  rm -rf "$stage"
  mkdir -p "$stage" || return 1
  leaf=$(basename "$dst")
  if ! "$@" "$src" "$stage/$leaf"; then rm -rf "$stage"; return 1; fi
  if ! mv "$stage/$leaf" "$dst"; then rm -rf "$stage"; return 1; fi
  rm -rf "$stage"
}

cmd_copy_app() {
  parse_src_dst "$@" || usage
  local src=$SRC dst=$DST
  [ -e "$src" ] || die "no such file: $src"
  [ -e "$dst" ] && die "destination already exists: $dst"
  move_via_staging "$src" "$dst" ditto || die "ditto failed for $src"
  echo "copied=$dst"
}

# 一份廉价的结构签名：相对路径、普通文件的大小、以及符号链接指到哪里。不是内容哈希——
# 它足以发现复制被截断、中断或只做了一半，而这正是"能不能删源"需要知道的。
tree_signature() {  # $1 = bundle root
  local root=$1 line size
  find "$root" -mindepth 1 \( -type f -o -type l -o -type d \) 2>/dev/null | LC_ALL=C sort |
  while IFS= read -r line; do
    local rel=${line#"$root"}
    if [ -L "$line" ]; then
      printf '%s\tlink\t%s\n' "$rel" "$(readlink "$line")"
    elif [ -d "$line" ]; then
      printf '%s\tdir\n' "$rel"
    elif [ -f "$line" ]; then
      size=$(stat -f %z "$line" 2>/dev/null)
      printf '%s\tfile\t%s\n' "$rel" "$size"
    fi
  done
}

cmd_move_app() {
  parse_src_dst "$@" || usage
  local src=$SRC dst=$DST
  [ -e "$src" ] || die "no such file: $src"
  [ -e "$dst" ] && die "destination already exists: $dst"

  local destdir mode
  destdir=$(dirname "$dst")
  mkdir -p "$destdir" || die "cannot create $destdir"

  if [ -n "$STAGING_DIR" ]; then
    # 传了 --staging-dir 就统一走暂存，不再分同卷/跳卷两条路径（design D6）。
    move_via_staging "$src" "$dst" ditto || die "ditto failed for $src"
    [ "$(tree_signature "$src")" = "$(tree_signature "$dst")" ] ||
      { warn "copied tree does not match the source; source kept at $src"; exit 1; }
    mode=staged
    rm -rf "$src" && echo "source-removed=yes" ||
      { echo "source-removed=no"; warn "could not remove the source at $src"; }
  elif [ "$(stat -f %d "$src")" = "$(stat -f %d "$destdir")" ]; then
    mv "$src" "$dst" || die "mv failed for $src"
    mode=same-volume
  else
    # On different volumes the delete must not happen before the copy is known good, so the
    # source survives a failed copy (D7).
    ditto "$src" "$dst" || { warn "copy failed; source kept at $src"; exit 1; }
    [ "$(tree_signature "$src")" = "$(tree_signature "$dst")" ] ||
      { warn "copied tree does not match the source; source kept at $src"; exit 1; }
    mode=cross-volume
    if rm -rf "$src"; then
      echo "source-removed=yes"
    else
      echo "source-removed=no"
      warn "could not remove the source at $src"
    fi
  fi

  echo "mode=$mode"
  echo "moved=$dst"
}

# --- 磁盘镜像 --------------------------------------------------------------
# 只把用户选中的那个 app 复制出来，绝不整卷复制：经典 DMG 布局里那个 /Applications 是指向
# 真实 /Applications 的符号链接，跟着它走就会把宿主的整个 Applications 拖进受管存储（D7）。

cmd_mount_dmg() {
  [ $# -eq 1 ] || usage
  local dmg=$1 out tmp
  [ -e "$dmg" ] || die "no such file: $dmg"

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/maclator-dmg.XXXXXX") || die "cannot create a temp directory"
  out=$(hdiutil attach -nobrowse -readonly -plist "$dmg" 2>"$tmp/err") || {
    warn "hdiutil attach failed: $(cat "$tmp/err")"; rm -rf "$tmp"; exit 1
  }
  printf '%s\n' "$out" > "$tmp/plist"

  # The plist has one system-entities array whose entries may or may not carry a mount-point.
  local mounts=()
  local n count i
  count=$(/usr/libexec/PlistBuddy -c 'Print system-entities' "$tmp/plist" 2>/dev/null | grep -c 'Dict {' || echo 0)
  for i in $(seq 0 $(( count - 1 ))); do
    local m
    m=$(/usr/libexec/PlistBuddy -c "Print system-entities:$i:mount-point" "$tmp/plist" 2>/dev/null) || continue
    [ -n "$m" ] && mounts+=("$m")
  done
  rm -rf "$tmp"

  [ "${#mounts[@]}" -ge 1 ] || die "no mount point in the image"
  if [ "${#mounts[@]}" -gt 1 ]; then
    warn "image mounted more than one volume; using ${mounts[0]}"
  fi
  echo "mount=${mounts[0]}"
}

cmd_unmount_dmg() {
  [ $# -eq 1 ] || usage
  local mount=$1
  [ -d "$mount" ] || die "not a mount point: $mount"
  hdiutil detach "$mount" >/dev/null 2>&1 || warn "could not detach $mount"
  echo "unmounted=$mount"
}

apps_at_root() {  # $1 = 目录；打印其中所有 .app 目录（不管能不能用）
  local p
  for p in "$1"/*.app; do
    [ -d "$p" ] || continue
    printf '%s\n' "$p"
  done
}

launchable_at_root() {  # $1 = 目录；只打印主可执行文件可用的那些
  local p exe
  local roots
  roots=$(apps_at_root "$1")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    exe=$(resolve_main_executable "$p" 2>/dev/null) || continue
    is_executable_file "$exe" && printf '%s\n' "$p"
  done <<EOF
$roots
EOF
}

cmd_copy_from_dmg() {
  parse_src_dst "$@" || usage
  local dmg=$SRC dst=$DST
  local mount
  mount=$(cmd_mount_dmg "$dmg") || { warn "mount reported a failure"; exit 1; }
  mount=${mount#mount=}
  # The mount must come off again on every path out of here.
  trap 'hdiutil detach "$mount" >/dev/null 2>&1 || true' EXIT

  [ -e "$dst" ] && { echo "unmounted=$mount"; die "destination already exists: $dst"; }

  # 工具要求 POSIX 可解析：命令替换代替进程替换（解析期兼容 /bin/sh，见文件头注释）。
  local all='' launchable='' line
  line=$(apps_at_root "$mount")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ -n "$all" ]; then all="$all
$line"; else all="$line"; fi
  done <<EOF
$line
EOF
  line=$(launchable_at_root "$mount")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ -n "$launchable" ]; then launchable="$launchable
$line"; else launchable="$line"; fi
  done <<EOF
$line
EOF

  # 有 .app 但主可执行文件不能用，和根本没有 .app 是两回事：前者说明这个应用起不来，
  # 后者才说明这压根不是放应用的镜像。分开报，用户才知道该去修什么。
  # 列表用换行分隔的字符串（sh 3.2 无关联数组，见文件头注释）；判空用 test -n。
  if [ -z "$launchable" ]; then
    if [ -n "$all" ]; then
      local why first
      first=$(printf '%s\n' "$all" | head -1)
      why=$(resolve_main_executable "$first" 2>&1 >/dev/null | head -1)
      echo "unmounted=$mount"
      die "$dmg holds an application whose main program cannot run ($why)"
    fi
    echo "unmounted=$mount"; die "no application bundle at the root of $dmg"
  fi
  # 零个或多个用换行行数判断（非空即至少一行）。
  local launch_count
  launch_count=$(printf '%s\n' "$launchable" | grep -c .)
  if [ "$launch_count" -gt 1 ]; then
    warn "the image holds several apps; pick one:" >&2
    printf '  %s\n' "$launchable" | sed 's/^/  /' >&2
    echo "unmounted=$mount"; die "several application bundles in $dmg"
  fi

  local first
  first=$(printf '%s\n' "$launchable" | head -1)
  move_via_staging "$first" "$dst" ditto || { echo "unmounted=$mount"; die "ditto failed for $first"; }
  echo "mount=$mount"
  echo "copied=$dst"
  hdiutil detach "$mount" >/dev/null 2>&1 || true
  trap - EXIT
  echo "unmounted=$mount"
}

# --- zip 归档 -----------------------------------------------------------------
# 用 ditto 而不是 unzip：它保住 framework 的符号链接、把 AppleDouble 前缀还原成资源叉而不是
# 留下一堆 __MACOSX 文件，也记录可执行位。--sequesterRsrc 只在真有资源叉时才产出 __MACOSX，
# 所以普通归档解出来是干净的。解包目标永远是一个新目录：两种工具都不会写到它外面（实测
# ../ 与绝对路径都会被剥掉），但固定一个位置能让调用方"在里面找 .app"这一步站得住（D7）。

cmd_unzip_app() {
  [ $# -eq 2 ] || usage
  local zip=$1 workdir=$2
  [ -e "$zip" ] || die "no such file: $zip"
  [ -d "$workdir" ] || mkdir -p "$workdir" || die "cannot create $workdir"

  local out
  out=$(mktemp -d "$workdir/unzip.XXXXXX") || die "cannot create a directory in $workdir"
  ditto -x -k --sequesterRsrc "$zip" "$out" || { rm -rf "$out"; die "ditto could not extract $zip"; }
  echo "extracted=$out"
}

# --- LaunchServices ----------------------------------------------------------------------
# Swift 安装器优先用公开的 LSRegisterURL（任务 3.7）；这两个只是它的 shell 兜底，且绝不能
# 让安装失败，因为 /Applications 反正会被系统扫。

cmd_register() {
  [ $# -eq 1 ] || usage
  local bundle=$1
  [ -d "$bundle" ] || die "not an application bundle: $bundle"
  if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$bundle" >/dev/null 2>&1 || warn "lsregister reported a failure for $bundle"
    echo "registered=$bundle"
  else
    echo "skipped=lsregister-unavailable"
    warn "lsregister is unavailable; the system scan will pick $bundle up"
  fi
}

cmd_unregister() {
  [ $# -eq 1 ] || usage
  local bundle=$1
  if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -u "$bundle" >/dev/null 2>&1 || warn "lsregister reported a failure for $bundle"
    echo "unregistered=$bundle"
  else
    echo "skipped=lsregister-unavailable"
    warn "lsregister is unavailable; $bundle's registration will linger in the database"
  fi
}

# --- 兼容性顾问代理（D18/任务 10.3） ------------------------------------------------
# 打包形态：代理到同 bundle 的 Maclator Installer --compat-plan（Swift，无 python3）。
# 仓库形态：回退到 scripts/electron-repack 的只读 plan（开发期，需要 python3）。
cmd_repack_app() {
  [ $# -eq 2 ] || usage
  local src=$1 out=$2 here cli runtime
  [ -d "$src" ] || die "not an application bundle: $src"
  here=$(cd "$(dirname "$0")" && pwd)
  cli="$here/electron-repack/electron-repack"
  [ -x "$cli" ] || die "repack engine not bundled (expected $cli)"
  command -v python3 >/dev/null 2>&1 || die "python3 is required for the repack build; install Xcode Command Line Tools"
  runtime=${E43_RUNTIME:-${MACLATOR_REPACK_RUNTIME_DIR:-$HOME/.maclator/repack-runtimes}/43.9.1/Electron.app}
  [ -d "$runtime" ] || die "Electron 43.9.1 runtime not found: $runtime"
  signing=${REPACK_SIGNING:-ad-hoc}
  "$cli" build --source-app "$src" --runtime "$runtime" --out "$out" \
    --target-macos 12 --signing "$signing" --readiness zcode --probe-timeout 3 >/dev/null \
    || die "repack build failed"
  echo "repacked=$out"
}

cmd_compat_plan() {
  [ $# -eq 1 ] || usage
  local app=$1 here bin cli
  here=$(cd "$(dirname "$0")" && pwd)
  bin="$(cd "$here/../.." 2>/dev/null && pwd)/MacOS/Maclator Installer"
  if [ -x "$bin" ]; then
    exec "$bin" --compat-plan "$app"
  fi
  cli="$here/electron-repack/electron-repack"
  if [ -x "$cli" ]; then
    exec "$cli" plan --source-app "$app" --readiness zcode
  fi
  die "no compat-plan provider found"
}

# --- 命令分发 ---------------------------------------------------------------------------
main() {
  [ $# -ge 1 ] || usage
  local cmd=$1; shift
  case "$cmd" in
    arch)          cmd_arch "$@";;
    identity)      cmd_identity "$@";;
    sanitize-name) cmd_sanitize_name "$@";;
    sanitize-id)   cmd_sanitize_id "$@";;
    log-name)      cmd_log_name "$@";;
    assert-inside) cmd_assert_inside "$@";;
    state-dir)     cmd_state_dir "$@";;
    state-init)    cmd_state_init "$@";;
    state-read)    cmd_state_read "$@";;
    state-list)    cmd_state_list "$@";;
    state-get)     cmd_state_get "$@";;
    state-put)     cmd_state_put "$@";;
    state-del)     cmd_state_del "$@";;
    runtime)       cmd_runtime "$@";;
    plan)          cmd_plan "$@";;
    compat-plan)   cmd_compat_plan "$@";;
    repack-app)    cmd_repack_app "$@";;
    badge-state)   cmd_badge_state "$@";;
    version-ge)    cmd_version_ge "$@";;
    badge-refresh) cmd_badge_refresh "$@";;
    copy-app)      cmd_copy_app "$@";;
    move-app)      cmd_move_app "$@";;
    mount-dmg)     cmd_mount_dmg "$@";;
    unmount-dmg)   cmd_unmount_dmg "$@";;
    copy-from-dmg) cmd_copy_from_dmg "$@";;
    unzip-app)     cmd_unzip_app "$@";;
    register)      cmd_register "$@";;
    unregister)    cmd_unregister "$@";;
    -h|--help)     usage;;
    *)             die "unknown command: $cmd";;
  esac
}

main "$@"