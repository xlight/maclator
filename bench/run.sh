#!/bin/sh
# 性能测量统一入口（tasks 4.1 / 1.5 / 6.1–6.2）。
#
#   bench/run.sh [--repeat N] [--with-load <app>] [--fail-on-regression] [--baseline DIR]
#
# 默认本机执行：不读 HACK，不需要另一台开发机（design D1）。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPEAT=10
LOAD_APP=""
REPACK_APP=""
FAIL=0
INFLATION_BUDGET=""
BASELINE="$HERE/baseline"

# 两种写法都支持：`--repeat 5` 与 `--repeat=5`（tasks 写的是前者）。
while [ $# -gt 0 ]; do
  arg=$1; shift
  case "$arg" in
    --maclator-arg)
      # Extra argument forwarded to maclator (e.g. `--maclator-arg --no-aot`).
      [ $# -ge 1 ] || { echo "error: $arg needs a value" >&2; exit 2; }
      MACLATOR_EXTRA_ARGS="$MACLATOR_EXTRA_ARGS $1"; shift ;;
    --repeat|--with-load|--with-repack|--baseline|--inflation-budget)
      [ $# -ge 1 ] || { echo "error: $arg needs a value" >&2; exit 2; }
      val=$1; shift
      case "$arg" in
        --repeat)    REPEAT=$val ;;
        --with-load) LOAD_APP=$val ;;
        --with-repack) REPACK_APP=$val ;;
        --baseline)  BASELINE=$val ;;
        --inflation-budget) INFLATION_BUDGET=$val ;;
      esac
      ;;
    --repeat=*)    REPEAT=${arg#*=} ;;
    --with-load=*) LOAD_APP=${arg#*=} ;;
    --with-repack=*) REPACK_APP=${arg#*=} ;;
    --baseline=*)  BASELINE=${arg#*=} ;;
    --inflation-budget=*) INFLATION_BUDGET=${arg#*=} ;;
    --fail-on-regression) FAIL=1 ;;
    --maclator-arg=*) MACLATOR_EXTRA_ARGS="$MACLATOR_EXTRA_ARGS ${arg#*=}" ;;
    -h|--help)     sed -n '3,6p' "$0"; exit 0 ;;
    *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
  esac
done

SCENE=idle
[ -n "$LOAD_APP" ] && SCENE=load

ENV=$(mktemp "${TMPDIR:-/tmp}/maclator-env.XXXXXX") || exit 1
CASES=$(mktemp -d "${TMPDIR:-/tmp}/maclator-cases.XXXXXX") || exit 1

# 收尾：释放锁、删临时文件、停掉我们起的负载应用
LOAD_PID=""
cleanup() {
  if [ -n "$LOAD_PID" ]; then
    kill -TERM "$LOAD_PID" 2>/dev/null || true
    sleep 2
    pkill -9 -f "bin/maclator" 2>/dev/null || true
  fi
  rm -rf "$LOCK" "$ENV" "$CASES" 2>/dev/null || true
}

# --- 运行锁（design D12 / tasks 6.1–6.2）--------------------------------
LOCK="$HERE/.run.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -f "$LOCK/pid" ]; then
    old=$(cat "$LOCK/pid" 2>/dev/null)
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
      echo "error: another measurement is running (pid $old)" >&2
      exit 3
    fi
  fi
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || { echo "error: cannot take the run lock" >&2; exit 3; }
fi
echo $$ > "$LOCK/pid"
trap cleanup EXIT INT TERM

# --- 前置条件（tasks 1.5）-----------------------------------------------
/bin/sh "$HERE/env.sh" > "$ENV" 2>/dev/null || { echo "error: env.sh failed" >&2; exit 1; }
missing=$(sed -n 's/^prereq_missing=//p' "$ENV")
if [ -n "$missing" ] && [ "$missing" != "none" ]; then
  echo "error: missing prerequisites: $missing" >&2
  sed -n 's/^prereq_/  /p' "$ENV" >&2
  exit 1
fi

# --- 负载场景：启动被测应用 ---------------------------------------------
if [ -n "$LOAD_APP" ]; then
  [ -e "$LOAD_APP" ] || { echo "error: no such app: $LOAD_APP" >&2; exit 1; }
  echo "starting load: $LOAD_APP"
  open "$LOAD_APP" 2>/dev/null || { echo "error: cannot open $LOAD_APP" >&2; exit 1; }
  # 等它稳定：轮询进程数（最多 40 秒）
  i=0; n=0
  while [ "$i" -lt 40 ]; do
    n=$(ps -ax -o command= 2>/dev/null | grep -c -F "$(basename "$LOAD_APP")")
    [ "${n:-0}" -gt 0 ] && break
    sleep 1
    i=$((i + 1))
  done
  if [ "${n:-0}" -eq 0 ]; then
    echo "error: the load app did not start" >&2
    exit 1
  fi
  # 注意：basename 已经带 .app，不能再拼一个（会找不到进程，导致清理失效）
  LOAD_PID=$(pgrep -f "$(basename "$LOAD_APP")/Contents/MacOS/MaclatorWrapper" 2>/dev/null | head -1)
fi

# --- 跑用例 -------------------------------------------------------------
export MACLATOR_EXTRA_ARGS
echo "== L0 计算 =="
/bin/sh "$HERE/cases/00-cpu.sh" "$REPEAT" > "$CASES/cpu.txt" 2>"$CASES/cpu.err" || {
    echo "error: L0 case failed:" >&2; sed -n '1,5p' "$CASES/cpu.err" >&2; exit 1; }

echo "== 启动耗时 =="
/bin/sh "$HERE/cases/05-startup.sh" "$REPEAT" > "$CASES/startup.txt" 2>"$CASES/startup.err" || {
    echo "warning: startup case failed:" >&2; sed -n '1,3p' "$CASES/startup.err" >&2; }

if [ -n "$LOAD_APP" ]; then
  echo "== L3 资源 =="
  /bin/sh "$HERE/cases/30-resources.sh" "$LOAD_APP" "$REPEAT" 5 > "$CASES/res.txt" 2>/dev/null || true
fi

if [ -n "$REPACK_APP" ]; then
  echo "== L4 repack =="
  /bin/sh "$HERE/cases/40-repack.sh" "$REPACK_APP" > "$CASES/repack.txt" 2>"$CASES/repack.err" || {
    echo "warning: repack case failed:" >&2; sed -n '1,3p' "$CASES/repack.err" >&2; }
fi

# --- 报告 ---------------------------------------------------------------
ARGS="$ENV $CASES/cpu.txt"
[ -f "$CASES/startup.txt" ] && ARGS="$ARGS $CASES/startup.txt"
[ -f "$CASES/res.txt" ] && ARGS="$ARGS $CASES/res.txt"
[ -f "$CASES/repack.txt" ] && ARGS="$ARGS $CASES/repack.txt"
# shellcheck disable=SC2086
python3 "$HERE/report.py" --baseline "$BASELINE" --scene "$SCENE" $([ "$FAIL" = 1 ] && echo --fail-on-regression) ${INFLATION_BUDGET:+--inflation-budget "$INFLATION_BUDGET"} $ARGS
RC=$?
echo "bench_done scene=$SCENE rc=$RC"
exit "$RC"
