// 品牌标记渲染器：一份几何，多个出口。
//
//   brand-icon icon <out.png> <size>          画板 + 完整标记（App 图标）
//   brand-icon mark <out.png> <size>          透明底 + 白色标记（按尺寸自动选档）
//   brand-icon mark-compact <out.png> <size>  透明底 + 白色菱形（强制紧凑档）
//   brand-icon svg <out.svg>                  把同一份几何写成 SVG
//
// 几何常量全部以 1024 画布为单位，按 size/1024 缩放，不随尺寸调整任何比例（design D2）。
// 档位规则：描边 = size × 84/1024，小于 2px 时省略方框（design D3）。

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

static const CGFloat kCanvas   = 1024.0;
static const CGFloat kPad      = 82.0;     // 画板内缩（位图图标必须自带的 mask）
static const CGFloat kSide     = 860.0;    // 画板边长
static const CGFloat kRadius   = 193.5;    // 画板圆角（22.5%）
static const CGFloat kSqSide   = 392.0;    // 方框边长
static const CGFloat kSqCx     = 414.0;    // 方框中心
static const CGFloat kSqStroke = 84.0;     // 方框笔画
static const CGFloat kSqRadius = 88.0;     // 方框圆角（22.5%）
static const CGFloat kDiSide   = 320.0;    // 菱形边长
static const CGFloat kDiCx     = 580.0;    // 菱形中心
static const CGFloat kDiRadius = 58.0;     // 菱形圆角

// D9：上浅下深，顺着系统打光。画布 y 向上，所以顶部取 kCanvas - y。
static NSColor *topColor(void)    { return [NSColor colorWithSRGBRed:0.13 green:0.74 blue:0.78 alpha:1.0]; }
static NSColor *bottomColor(void) { return [NSColor colorWithSRGBRed:0.24 green:0.47 blue:0.96 alpha:1.0]; }

static BOOL fullTier(CGFloat size) {
    // design D3：描边小于 2px 时省略方框。
    return size * kSqStroke / kCanvas >= 2.0;
}

static BOOL write_png(NSImage *image, NSString *path, size_t px) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:(NSInteger)px
                      pixelsHigh:(NSInteger)px
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                      isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace
                   bytesPerRow:0
                    bitsPerPixel:0];
    if (!rep) return NO;

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext setCurrentContext:ctx];
    [[NSColor clearColor] set];
    NSRectFill(NSMakeRect(0, 0, px, px));
    [image drawInRect:NSMakeRect(0, 0, px, px)
             fromRect:NSZeroRect
            operation:NSCompositingOperationSourceOver
             fraction:1.0
       respectFlipped:NO
                hints:@{NSImageHintInterpolation: @(NSImageInterpolationHigh)}];
    [ctx flushGraphics];
    [NSGraphicsContext restoreGraphicsState];

    NSData *data = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return data != nil && [data writeToFile:path atomically:YES];
}

// 画板：圆角方块 + 上浅下深的渐变。
static void draw_plate(void) {
    NSRect body = NSMakeRect(kPad, kPad, kSide, kSide);
    NSBezierPath *plate = [NSBezierPath bezierPathWithRoundedRect:body
                                                         xRadius:kRadius
                                                         yRadius:kRadius];
    NSGradient *grad = [[NSGradient alloc] initWithStartingColor:topColor()
                                                  endingColor:bottomColor()];
    [grad drawInBezierPath:plate angle:-90];
}

static NSBezierPath *diamond_path(CGFloat diY) {
    NSRect di = NSMakeRect(kDiCx - kDiSide / 2, diY - kDiSide / 2, kDiSide, kDiSide);
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:di
                                                     xRadius:kDiRadius
                                                     yRadius:kDiRadius];
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:kDiCx yBy:diY];
    [t rotateByDegrees:45];
    [t translateXBy:-kDiCx yBy:-diY];
    [p transformUsingAffineTransform:t];
    return p;
}

// 完整标记：方框 + 菱形。画布 y 向上，所以中心 y 取 kCanvas - kCx。
static void draw_mark_full(void) {
    [[NSColor whiteColor] set];

    CGFloat sqY = kCanvas - kSqCx;
    NSRect sq = NSMakeRect(kSqCx - kSqSide / 2, sqY - kSqSide / 2, kSqSide, kSqSide);
    NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:sq
                                                         xRadius:kSqRadius
                                                         yRadius:kSqRadius];
    frame.lineWidth = kSqStroke;
    [frame stroke];

    [diamond_path(kCanvas - kDiCx) fill];
}

// 紧凑档：只有菱形。
static void draw_mark_compact(void) {
    [[NSColor whiteColor] set];
    [diamond_path(kCanvas - kDiCx) fill];
}

// 所有绘制都用 1024 坐标，这里统一缩放到目标边长。
static void begin_scaled(CGFloat px) {
    NSAffineTransform *s = [NSAffineTransform transform];
    [s scaleXBy:px / kCanvas yBy:px / kCanvas];
    [s concat];
}

static NSImage *render_icon(CGFloat px) {
    NSImage *canvas = [[NSImage alloc] initWithSize:NSMakeSize(px, px)];
    [canvas lockFocus];
    begin_scaled(px);
    draw_plate();
    draw_mark_full();
    [canvas unlockFocus];
    return canvas;
}

static NSImage *render_mark(CGFloat px, BOOL compact) {
    NSImage *canvas = [[NSImage alloc] initWithSize:NSMakeSize(px, px)];
    [canvas lockFocus];
    begin_scaled(px);
    if (compact || !fullTier(px)) draw_mark_compact();
    else                          draw_mark_full();
    [canvas unlockFocus];
    return canvas;
}

// ---- 供 icon-badger 复用（几何仍只有这一份，design D6） ----

BOOL brand_icon_full_tier(CGFloat size) { return fullTier(size); }

// 把标记画进 rect：rect 对应 1024 画布的完整区域，所以标记自带 8% 内缩。
void brand_icon_draw_mark_in_rect(NSRect rect, BOOL compact) {
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:rect.origin.x yBy:rect.origin.y];
    [t scaleXBy:rect.size.width / kCanvas yBy:rect.size.height / kCanvas];
    [t concat];
    if (compact) draw_mark_compact();
    else         draw_mark_full();
    [NSGraphicsContext restoreGraphicsState];
}

static void write_svg(NSString *path) {
    NSString *svg =
        @"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1024\" height=\"1024\" viewBox=\"0 0 1024 1024\">\n"
         "  <defs>\n"
         "    <linearGradient id=\"g\" x1=\"0\" y1=\"0\" x2=\"0\" y2=\"1\">\n"
         "      <stop offset=\"0\" stop-color=\"#21BDC7\"/>\n"
         "      <stop offset=\"1\" stop-color=\"#3D78F5\"/>\n"
         "    </linearGradient>\n"
         "  </defs>\n"
         "  <rect x=\"82\" y=\"82\" width=\"860\" height=\"860\" rx=\"193.5\" fill=\"url(#g)\"/>\n"
         "  <rect x=\"218\" y=\"218\" width=\"392\" height=\"392\" rx=\"88\" fill=\"none\" stroke=\"#ffffff\" stroke-width=\"84\"/>\n"
         "  <rect x=\"420\" y=\"420\" width=\"320\" height=\"320\" rx=\"58\" fill=\"#ffffff\" transform=\"rotate(45 580 580)\"/>\n"
         "</svg>\n";
    [svg writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

static void usage(void) {
    fprintf(stderr,
        "usage: brand-icon icon <out.png> <size>\n"
        "       brand-icon mark <out.png> <size>\n"
        "       brand-icon mark-compact <out.png> <size>\n"
        "       brand-icon svg <out.svg>\n");
}

// 被 icon-badger 一起编译时不要 main（两个文件各有一个 main 会 duplicate symbol）。
#ifndef BRAND_ICON_NO_MAIN
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) { usage(); return 2; }
        NSString *mode = [NSString stringWithUTF8String:argv[1]];
        NSString *out  = [NSString stringWithUTF8String:argv[2]];

        if ([mode isEqualToString:@"svg"]) {
            write_svg(out);
            printf("svg=%s\n", out.UTF8String);
            return 0;
        }

        if (argc != 4) { usage(); return 2; }
        CGFloat size = (CGFloat)atof(argv[3]);
        if (size < 1) { fprintf(stderr, "error: bad size\n"); return 2; }

        NSImage *image = nil;
        if      ([mode isEqualToString:@"icon"])         image = render_icon(size);
        else if ([mode isEqualToString:@"mark"])         image = render_mark(size, NO);
        else if ([mode isEqualToString:@"mark-compact"]) image = render_mark(size, YES);
        else { usage(); return 2; }

        if (!write_png(image, out, (size_t)size)) {
            fprintf(stderr, "error: cannot write %s\n", out.UTF8String);
            return 1;
        }
        printf("icon=%s size=%ld\n", out.UTF8String, (long)size);
        return 0;
    }
}
#endif  // BRAND_ICON_NO_MAIN
