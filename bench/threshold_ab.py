#!/usr/bin/env python3
'''A/B the JIT-008 threshold on the seven bench/app workloads (no-AOT startup).

The invocation shapes mirror bench/check_compat.py: five CLI --version checks and
two Electron ELECTRON_RUN_AS_NODE checks. Timings are wall time from process start
to exit. Diagnostics env vars are removed so they cannot bias timings.

Regression rule (mirrors bench/report.py): T96 median slower than T24 by more
than 10% AND by more than T96's CV% (the current/candidate sample).
'''
import argparse, glob, hashlib, json, os, shutil, statistics, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BENCH = os.path.join(ROOT, 'bench')
LOCK = os.path.join(BENCH, '.run.lock')
BIN = os.environ.get('MACLATOR_BIN', os.path.join(ROOT, 'target', 'release', 'maclator'))
SYS = os.environ.get('MACLATOR_SYSROOT')
if not SYS:
    cands = sorted(glob.glob(os.path.expanduser('~/maclator-sysroot/*/')))
    SYS = cands[0].rstrip('/') if cands else ''

THRESHOLDS = (24, 96)
REGRESSION_THRESHOLD = 10.0
TIMEOUT = 300
CHECKS = [
    ('rg', 'bench/apps/cli/bin/rg', ['--version'], 'ripgrep', False),
    ('fd', 'bench/apps/cli/bin/fd', ['--version'], 'fd', False),
    ('jq', 'bench/apps/cli/bin/jq', ['--version'], 'jq', False),
    ('Chromium', 'bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium', ['--version'], 'Chromium', False),
    ('codex', 'bench/apps/codex-arm64/ChatGPT.app/Contents/MacOS/ChatGPT', ['--version'], '26.', False),
    ('vscode', 'bench/apps/vscode/Visual Studio Code.app/Contents/MacOS/Code', ['-e', "console.log('OK')"], 'OK', True),
    ('dsh', 'bench/apps/dsh/arm64/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness', ['-e', "console.log('OK')"], 'OK', True),
]

def fail(msg, code=1):
    print('error: ' + msg, file=sys.stderr)
    sys.exit(code)

def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return False

def acquire_lock():
    for _ in range(3):
        try:
            os.mkdir(LOCK)
            with open(os.path.join(LOCK, 'pid'), 'w') as f:
                f.write(str(os.getpid()))
            return
        except FileExistsError:
            old = None
            try:
                old = int(open(os.path.join(LOCK, 'pid')).read().strip())
            except Exception:
                pass
            if old and pid_alive(old):
                fail(f'another measurement is running (pid {old})', 3)
            shutil.rmtree(LOCK, ignore_errors=True)
    fail('cannot take the run lock', 3)

def release_lock():
    shutil.rmtree(LOCK, ignore_errors=True)

def env_fingerprint():
    env = dict(os.environ)
    env['MACLATOR_BIN'] = BIN
    p = subprocess.run(['/bin/sh', os.path.join(BENCH, 'env.sh')], capture_output=True, text=True, env=env)
    if p.returncode != 0:
        fail('bench/env.sh failed: ' + p.stderr.strip()[:200], 2)
    return p.stdout.strip().splitlines()

def order(n):
    '''ABBA blocks (24,96,96,24); for odd n the last pair is (24,96).'''
    seq = []
    a = b = 0
    while a < n or b < n:
        for t in (24, 96, 96, 24):
            if t == 24 and a < n:
                seq.append(t); a += 1
            elif t == 96 and b < n:
                seq.append(t); b += 1
    return seq

def base_env():
    env = dict(os.environ)
    for k in ('MACLATOR_JIT_THRESHOLD', 'MACLATOR_STATS', 'MACLATOR_FALLBACK_HIST'):
        env.pop(k, None)
    return env

def run_once(app, threshold, path, args, needle, electron):
    env = base_env()
    env['MACLATOR_JIT_THRESHOLD'] = str(threshold)
    if electron:
        env['ELECTRON_RUN_AS_NODE'] = '1'
    else:
        env.pop('ELECTRON_RUN_AS_NODE', None)
    cmd = [BIN, '--no-aot', '--sysroot', SYS, os.path.join(ROOT, path)] + args
    t0 = time.perf_counter()
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=TIMEOUT, env=env)
        ms = (time.perf_counter() - t0) * 1000.0
    except subprocess.TimeoutExpired:
        fail(f'{app} T={threshold}: timeout after {TIMEOUT}s')
    if p.returncode != 0:
        fail(f'{app} T={threshold}: rc={p.returncode} out={(p.stdout + p.stderr)[:200]!r}')
    out = p.stdout if electron else p.stdout + p.stderr
    if needle not in out:
        fail(f'{app} T={threshold}: missing {needle!r} in output {out[:200]!r}')
    return ms

def summary(xs):
    med = statistics.median(xs)
    mad = statistics.median([abs(x - med) for x in xs])
    mean = statistics.mean(xs)
    sd = statistics.stdev(xs) if len(xs) > 1 else 0.0
    cv = (100.0 * sd / mean) if mean else 0.0
    return {'n': len(xs), 'median_ms': round(med, 2), 'mad_ms': round(mad, 2), 'cv_pct': round(cv, 2), 'samples_ms': [round(x, 2) for x in xs]}

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--repeat', type=int, default=10, help='samples per threshold (>=5, default 10; even gives full ABBA blocks)')
    ap.add_argument('--json', metavar='PATH', help='write full results as JSON')
    args = ap.parse_args()
    if args.repeat < 5:
        ap.error('--repeat must be >= 5')
    if not SYS or not os.path.isfile(os.path.join(SYS, 'dyld_shared_cache_arm64e')):
        fail('missing sysroot (set MACLATOR_SYSROOT or install ~/maclator-sysroot/*)')
    if not os.path.isfile(BIN) or not os.access(BIN, os.X_OK):
        fail('missing/not executable maclator: ' + BIN)
    for app, path, _, _, _ in CHECKS:
        if not os.path.exists(os.path.join(ROOT, path)):
            fail(f'missing workload {app}: {path}')
    seq = order(args.repeat)
    acquire_lock()
    try:
        fp = env_fingerprint()
        bin_sha = hashlib.sha256(open(BIN, 'rb').read()).hexdigest()
        print('threshold_ab: mode=no-AOT startup; binary=' + BIN)
        print('sysroot=' + SYS + '; repeat=' + str(args.repeat) + '; sequence=' + ','.join(map(str, seq)))
        print('== env fingerprint ==')
        for line in fp:
            print(line)
        print('== results (ms) ==')
        rows = []
        for app, path, run_args, needle, electron in CHECKS:
            print('running ' + app + ' ...', file=sys.stderr, flush=True)
            samples = {24: [], 96: []}
            for t in seq:
                samples[t].append(run_once(app, t, path, run_args, needle, electron))
            s24 = summary(samples[24]); s96 = summary(samples[96])
            change = 100.0 * (s96['median_ms'] - s24['median_ms']) / s24['median_ms'] if s24['median_ms'] else 0.0
            if change > REGRESSION_THRESHOLD and change > s96['cv_pct']:
                verdict = 'REGRESSION'
            elif change > REGRESSION_THRESHOLD:
                verdict = 'noise-only'
            else:
                verdict = 'ok'
            row = {'app': app, 'T24': s24, 'T96': s96, 'change_pct': round(change, 2), 'verdict': verdict}
            rows.append(row)
            print(f'{app:<10} T24 med={s24["median_ms"]:8.2f} mad={s24["mad_ms"]:6.2f} cv={s24["cv_pct"]:5.2f}%  T96 med={s96["median_ms"]:8.2f} mad={s96["mad_ms"]:6.2f} cv={s96["cv_pct"]:5.2f}%  change={change:+6.2f}%  {verdict}')
        regressions = [r for r in rows if r['verdict'] == 'REGRESSION']
        noise = [r for r in rows if r['verdict'] == 'noise-only']
        print('== verdict ==')
        if noise:
            print('noise-only (change > 10% but <= T96 CV): ' + ', '.join(r['app'] for r in noise))
        if regressions:
            print('FAIL: per-app regression: ' + ', '.join(r['app'] for r in regressions))
        else:
            print('PASS: no per-app regression (rule: T96 median slowdown >10% AND > T96 CV)')
        if args.json:
            with open(args.json, 'w') as f:
                json.dump({'mode': 'no-AOT startup', 'binary': BIN, 'bin_sha256': bin_sha, 'sysroot': SYS, 'repeat': args.repeat, 'sequence': seq, 'env': fp, 'rows': rows}, f, indent=2)
        if regressions:
            sys.exit(1)
    finally:
        release_lock()

if __name__ == '__main__':
    main()
