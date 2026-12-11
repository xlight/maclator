"""Exercise apps/brand-icon (geometry invariants, tier boundary, SVG output).

Compiles the renderer once, renders at several sizes, converts the PNGs to BMP with
`sips` (no third-party imaging library needed) and asserts the geometry constants from
design D2 plus the tier rule from design D3.

Note on coordinates: the renderer draws in a 1024 canvas whose y axis points down in the
output image, so a shape centred at canvas y = Y lands at image row Y.

Usage: check_brand_icon.py [path-to-main.m] [--keep]
"""
import argparse
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("src", nargs="?", type=Path,
                    default=Path(__file__).resolve().parent.parent / "apps" / "brand-icon" / "main.m")
parser.add_argument("--keep", action="store_true", help="keep the temp directory")
args = parser.parse_args()
SRC = args.src.resolve()

failures = []
passed = []


def check(name, condition, expected, actual):
    if condition:
        passed.append(name)
        print(f"PASS {name}", flush=True)
    else:
        failures.append(name)
        print(f"FAIL {name}: expected={expected!r} actual={actual!r}", flush=True)


def check_near(name, actual, expected, tol):
    check(name, actual is not None and abs(actual - expected) <= tol,
          f"{expected}±{tol}", actual)


def load_png(path):
    """用 sips 转成 32bpp BMP 再解析，返回 (w, h, rows[y][x] = (r,g,b,a))。"""
    bmp = str(path) + ".bmp"
    subprocess.run(["sips", "-s", "format", "bmp", str(path), "--out", bmp],
                   check=True, capture_output=True)
    data = open(bmp, "rb").read()
    off = struct.unpack_from("<I", data, 10)[0]
    w = struct.unpack_from("<i", data, 18)[0]
    h = struct.unpack_from("<i", data, 22)[0]
    bpp = struct.unpack_from("<H", data, 28)[0]
    if bpp != 32:
        raise SystemExit(f"unexpected BMP bpp {bpp} for {path}")
    top_down = h < 0
    h = abs(h)
    stride = ((bpp * w + 31) // 32) * 4
    rows = []
    for y in range(h):
        src_y = y if top_down else (h - 1 - y)
        base = off + src_y * stride
        rows.append([tuple(data[base + x * 4: base + x * 4 + 4][::-1]) for x in range(w)])
    return w, h, rows


def is_white(p):
    return p[3] > 200 and min(p[0], p[1], p[2]) > 235


def opaque(p):
    return p[3] > 8


def span(rows, y, pred):
    xs = [x for x, p in enumerate(rows[y]) if pred(p)]
    return (xs[0], xs[-1]) if xs else None


def segments(vals):
    """把递增的等差距值切成连续段。"""
    out = []
    start = prev = vals[0]
    for v in vals[1:]:
        if v != prev + 1:
            out.append((start, prev))
            start = v
        prev = v
    out.append((start, prev))
    return out


TMP = Path(tempfile.mkdtemp(prefix="maclator-brand-icon."))
BIN = TMP / "brand-icon"


def render(mode, name, size=None):
    out = TMP / name
    cmd = [str(BIN), mode, str(out)] + ([str(size)] if size else [])
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"renderer failed for {mode} {size}: {r.stderr}")
    return out


if not SRC.exists():
    raise SystemExit(f"missing {SRC}")
r = subprocess.run(["clang", "-arch", os.uname().machine, "-fobjc-arc",
                    "-framework", "AppKit", "-framework", "Foundation", "-O2",
                    "-o", str(BIN), str(SRC)], capture_output=True, text=True)
if r.returncode != 0:
    raise SystemExit(f"cannot compile the renderer: {r.stderr}")
print(f"compiled {SRC}", flush=True)

# --- 6.1 几何不变量（design D2） ---
w, h, rows = load_png(render("icon", "icon-1024.png", 1024))
check("1024 渲染尺寸正确", (w, h) == (1024, 1024), (1024, 1024), (w, h))

plate = span(rows, 512, opaque)
check_near("画板内缩 82（左边界）", plate and plate[0], 82, 1)
check_near("画板右边界 941（82+860-1）", plate and plate[-1], 941, 1)

# 方框：路径 392 + 两侧各 42 描边 = 外沿 476，中心 414
frame_row = span(rows, 414, is_white)
check_near("方框外沿左 176", frame_row and frame_row[0], 176, 2)
check_near("方框外沿右 652", frame_row and frame_row[-1], 652, 2)

# 在方框水平中线上竖扫，只应穿过上下两条边（菱形在 y=414 处也在，但被框包住）
col = segments([y for y in range(h) if is_white(rows[y][414])])
check("方框在 x=414 处只有上下两段", len(col) == 2, 2, len(col))
if len(col) == 2:
    check_near("方框上边外沿 176", col[0][0], 176, 2)
    check_near("方框下边外沿 652", col[1][1], 652, 2)

# 菱形：外接框 452（320 × √2），中心 (580, 580)；圆角 58 把顶点削掉约 24px
spans = [s for s in (span(rows, y, is_white) for y in range(h)) if s]
right_most = max(s[1] for s in spans)
check_near("菱形右顶点 ≈782", right_most, 782, 3)

# 只看 x>700 的区域：方框右沿在 652，那里只剩菱形，可以量出它的上下极点。
dia = [y for y in range(h) if any(is_white(rows[y][x]) for x in range(700, 1024))]
check("菱形只在画面下半部出现", dia and dia[0] > 300, True, dia and dia[0])
if dia:
    check_near("菱形中心 y = 580（上下极点中点）", (dia[0] + dia[-1]) // 2, 580, 4)

# --- 6.2 档位边界（design D3） ---
def has_frame(size):
    _, _, r = load_png(render("mark", f"mark-{size}.png", size))
    x = round(218 * size / 1024)
    y = round(414 * size / 1024)
    return is_white(r[y][x])


check("64px 标记含方框（描边 5.25px）", has_frame(64) is True, True, has_frame(64))
check("32px 标记含方框（描边 2.63px）", has_frame(32) is True, True, has_frame(32))
check("24px 标记不含方框（描边 1.97px）", has_frame(24) is False, False, has_frame(24))
check("16px 标记不含方框（描边 1.31px）", has_frame(16) is False, False, has_frame(16))

_, _, rc = load_png(render("mark-compact", "markc-64.png", 64))
cx, cy = round(218 * 64 / 1024), round(414 * 64 / 1024)
check("mark-compact 64px 不含方框", is_white(rc[cy][cx]) is False, False, is_white(rc[cy][cx]))

# --- SVG 出口 ---
text = render("svg", "icon.svg").read_text()
check("SVG 含画板", 'width="860"' in text and 'rx="193.5"' in text, True,
      'width="860"' in text and 'rx="193.5"' in text)
check("SVG 含方框", 'stroke-width="84"' in text, True, 'stroke-width="84"' in text)
check("SVG 含菱形", 'rotate(45 580 580)' in text, True, 'rotate(45 580 580)' in text)
check("SVG 渐变上浅下深（D9）",
      text.index("#21BDC7") < text.index("#3D78F5"), True,
      (text.index("#21BDC7"), text.index("#3D78F5")))

if not args.keep:
    shutil.rmtree(TMP, ignore_errors=True)

print()
print(f"{len(passed)} passed, {len(failures)} failed")
sys.exit(1 if failures else 0)
