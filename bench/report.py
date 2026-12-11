#!/usr/bin/env python3
"""把各用例的行协议输出汇总成报告（design D11 / tasks 4.2–4.5）。

    report.py [--baseline DIR] [--scene idle|load] [--fail-on-regression]
              <env-file> <case-output>...

三段输出：
  1. 环境指纹（含本机噪声底）
  2. 指标表（中位数 / MAD / CV / 倍率）
  3. 与基线对比（退化 / 噪声内 / 无退化）

只用标准库：这个仓库不引第三方依赖（D7 同原则）。
"""

import argparse
import json
import os
import sys
from pathlib import Path

REGRESSION_THRESHOLD = 10.0   # median_ms 相对变化超过它才算“疑似退化”（走 CV 门）
INFLATION_REGRESSION_THRESHOLD = 3.0  # 膨胀率是确定性指标，>3% 直接判退化，不经 CV 门
BASELINE_SCHEMA = 3                   # schema 2 = 旧字节口径，拒绝加载
FAIL_METRICS = ("median_ms", "inflation")  # --fail-on-regression 只看这两项
BUDGET_METRICS = ("inflation", "host_insn_per_guest")  # --inflation-budget 同时看字节与指令数
INFLATION_BUDGET = None       # 可选预算：设置后超预算只告警，不阻断（CLI --inflation-budget）
NOISE_WARN_CV = 10.0          # CV 超过它就把该项标为高噪声


def parse_env(path):
    env = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def parse_cases(paths):
    """行协议 -> {metric: {field: value}}。同名指标后面的覆盖前面的。"""
    metrics = {}
    for p in paths:
        for line in Path(p).read_text(encoding="utf-8").splitlines():
            if not line.startswith("metric="):
                continue
            parts = line.split()
            if not parts:
                continue
            name = parts[0][len("metric="):]
            entry = metrics.setdefault(name, {})
            for tok in parts[1:]:
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    entry[k] = v
    return metrics


def as_float(v, default=None):
    try:
        return float(v)
    except (TypeError, ValueError):
        return default


def fmt_bytes(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} GB"


def load_baseline(bdir, env_id, scene):
    if not bdir:
        return None, "no baseline dir"
    p = Path(bdir) / f"{env_id}-{scene}.json"
    if not p.exists():
        return None, "missing"
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except json.JSONDecodeError as e:
        return None, f"corrupt: {e}"
    if data.get("schema") != BASELINE_SCHEMA:
        return None, f"unsupported schema: {data.get('schema')} (expected {BASELINE_SCHEMA})"
    return data, "ok"


def save_baseline(bdir, env_id, scene, env, metrics):
    p = Path(bdir) / f"{env_id}-{scene}.json"
    p.parent.mkdir(parents=True, exist_ok=True)
    payload = {"schema": BASELINE_SCHEMA, "env": env, "scene": scene, "metrics": {}}
    for name, m in metrics.items():
        if name.startswith("_"):
            continue  # 运行元信息（aot 状态、预估耗时）不是指标，不进基线
        payload["metrics"][name] = {
            "median_ms": as_float(m.get("median_ms") or m.get("median")),
            "median_ratio": as_float(m.get("median_ratio")),
            "mad": as_float(m.get("mad")),
            "cv": as_float(m.get("cv")),
            "n": as_float(m.get("n")),
            "insn_guest": as_float(m.get("insn_guest")),
            "insn_host": as_float(m.get("insn_host")),
            "inflation": as_float(m.get("inflation")),
            "inflation_total": as_float(m.get("inflation_total")),
            "hot_bytes": as_float(m.get("hot_bytes")),
            "cold_bytes": as_float(m.get("cold_bytes")),
            "host_insn_static": as_float(m.get("host_insn_static")),
            "host_insn_per_guest": as_float(m.get("host_insn_per_guest")),
            "code_source": m.get("code_source"),
        }
    p.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    return p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--baseline", default=None)
    ap.add_argument("--scene", default="idle", choices=["idle", "load"])
    ap.add_argument("--fail-on-regression", action="store_true")
    ap.add_argument("--env-id", default=None, help="override env id for baseline carry-over")
    ap.add_argument("--inflation-budget", type=float, default=None, help="warn when a metric inflation exceeds this")
    ap.add_argument("env_file")
    ap.add_argument("case_outputs", nargs="+")
    args = ap.parse_args()

    env = parse_env(args.env_file)
    if args.env_id:
        env["env_id"] = args.env_id
    metrics = parse_cases(args.case_outputs)

    # --- 1. 环境指纹 ------------------------------------------------------
    print("== 环境 ==")
    for k in ("cpu_model", "phys_cores", "log_cores", "macos_version",
              "maclator", "aot_state", "translator_version", "env_id"):
        if k in env and env[k]:
            print(f"  {k}={env[k]}")
    print(f"  scene={args.scene}")

    # 前置条件
    missing = [k for k in ("maclator", "sysroot") if env.get(f"prereq_{k}") == "missing"]
    if missing:
        print("  前置缺失: " + ",".join(missing))

    # --- 2. 指标表 --------------------------------------------------------
    print("\n== 指标 ==")
    print(f"  {'metric':<14}{'median':>10}{'ratio':>8}{'MAD':>9}{'CV%':>8}{'n':>4}{'infl':>8}  噪声")
    order = sorted(metrics.keys(), key=lambda k: (k.startswith("_"), k))
    for name in order:
        m = metrics[name]
        if m.get("code_source") in ("interp", "verify") or m.get("counters") == "off":
            print(f"  {name:<14} (指标不适用: code_source={m.get('code_source')} counters={m.get('counters')})")
            continue
        if name.startswith("_"):
            v = m.get("text") or m.get("value") or ""
            print(f"  {name:<14}{v}")
            continue
        med = as_float(m.get("median_ms") or m.get("median"), 0)
        ratio = as_float(m.get("median_ratio"))
        mad = as_float(m.get("mad"), 0)
        cv = as_float(m.get("cv"), 0)
        n = int(as_float(m.get("n"), 0))
        flag = "  ⚠ 高噪声" if cv > NOISE_WARN_CV else ""
        ratio_txt = f"{ratio:.2f}x" if ratio is not None else "-"
        infl = as_float(m.get("inflation"))
        infl_txt = f"{infl:.1f}" if infl is not None else "-"
        print(f"  {name:<14}{med:>10.0f}{ratio_txt:>8}{mad:>9.0f}{cv:>8.1f}{n:>4}{infl_txt:>8}{flag}")

    # 膨胀率预算（可选）：只告警，不阻断执行/不改变退出码
    budget = args.inflation_budget if args.inflation_budget is not None else INFLATION_BUDGET
    if budget is not None:
        for n, m in metrics.items():
            if n.startswith("_"):
                continue
            for key in BUDGET_METRICS:
                v = as_float(m.get(key))
                if v is not None and v > budget:
                    print(f"  ⚠ 膨胀率超预算: {n} {key}={v:.2f} > {budget:.2f}")

    # 噪声底
    cvs = [as_float(m.get("cv"), 0) for n, m in metrics.items() if not n.startswith("_") and m.get("cv")]
    if cvs:
        print(f"\n  本机噪声底（各指标 CV 的最大值）: {max(cvs):.1f}%")
        print("  提示：小于该幅度的变化不可信")

    # --- 3. 基线对比 ------------------------------------------------------
    print("\n== 与基线对比 ==")
    env_id = env.get("env_id", "unknown")
    base, why = load_baseline(args.baseline, env_id, args.scene)

    if base is None:
        if why == "missing" and args.baseline:
            print("  无可用基线（missing）")
            p = save_baseline(args.baseline, env_id, args.scene, env, metrics)
            print(f"  已记录基线: {p}")
            return 0
        # A baseline file exists but cannot be used: this is an error, not "skip".
        print(f"  error: baseline unusable ({why})", file=sys.stderr)
        return 2

    regressions = []
    noise_only = []
    for name in order:
        m = metrics[name]
        if name.startswith("_"):
            continue
        b = (base.get("metrics") or {}).get(name)
        if not b:
            continue
        bm = as_float(b.get("median_ms"), 0)
        cur = as_float(m.get("median_ms") or m.get("median"), 0)
        cv = as_float(m.get("cv"), 0)
        if bm <= 0:
            continue
        change = 100.0 * (cur - bm) / bm
        if change > REGRESSION_THRESHOLD:
            if change > cv:
                regressions.append((name, change))
            else:
                noise_only.append((name, change))
        # Deterministic code-quality metrics: separate threshold, no CV gate.
        # `inflation` is bytes (legacy), `host_insn_per_guest` is instructions.
        for key in ("inflation", "host_insn_per_guest"):
            bi = as_float(b.get(key))
            ci = as_float(m.get(key))
            if bi and bi > 0 and ci is not None:
                ichange = 100.0 * (ci - bi) / bi
                if ichange > INFLATION_REGRESSION_THRESHOLD:
                    regressions.append((name + f" ({key})", ichange))

    if regressions:
        print("  退化:")
        for n, c in regressions:
            print(f"    {n:<14}{c:+.1f}%")
    if noise_only:
        print("  疑似退化（噪声内，不算退化）:")
        for n, c in noise_only:
            print(f"    {n:<14}{c:+.1f}%")
    if not regressions and not noise_only:
        print("  无退化")

    if args.fail_on_regression and regressions:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())