// 图标角标渲染器：把原应用的图标加上一个状态角标，产出一个完整的 .iconset。
//
//   icon-badger <输出.iconset> <状态> [图标源]
//
// 状态取自 installer-tool.sh 的 badge-state：ready / warning / error / unknown。
// 图标源可以是一个 .icns，也可以是一个 .app（走 NSWorkspace 取它的图标）。
//
// 为什么每个应用的角标要现做而不是预置几张：每个应用的图标都不一样（design D5）。
// 角标同时承载“这是走 maclator 的”和“它现在能不能跑”两层信息，所以配色必须区分状态。
//
// 尺寸集按社区惯例取 16/32/128/256/512 × {1x,2x}；.iconset 必须同时含 512x512 与
// 512x512@2x，否则 iconutil 会拒绝，图标在缩放时也会糊。

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

typedef NS_ENUM(NSInteger, BadgeState) {
    BadgeReady = 0,
    BadgeWarning,
    BadgeError,
    BadgeUnknown,
};

static BadgeState parse_state(NSString *s) {
    if ([s isEqualToString:@"ready"])   return BadgeReady;
    if ([s isEqualToString:@"warning"]) return BadgeWarning;
    if ([s isEqualToString:@"error"])   return BadgeError;
    return BadgeUnknown;
}

// 配色取系统的语义色：绿=就绪、黄=会退回软件渲染、红=跑不起来、灰=无法判定。
static NSColor *badge_color(BadgeState s) {
    switch (s) {
        case BadgeReady:   return [NSColor systemGreenColor];
        case BadgeWarning: return [NSColor systemYellowColor];
        case BadgeError:   return [NSColor systemRedColor];
        default:           return [NSColor systemGrayColor];
    }
}

// 状态符号画成几何图形而不是文字：16px 下的文字根本看不清，而勾/叹号/X 的形状还能辨认。
static void draw_glyph(BadgeState s, NSRect r) {
    [[NSColor whiteColor] set];
    switch (s) {
        case BadgeReady: {
            NSBezierPath *p = [NSBezierPath bezierPath];
            p.lineWidth = MAX(1.0, r.size.width * 0.16);
            p.lineCapStyle = NSLineCapStyleRound;
            p.lineJoinStyle = NSLineJoinStyleRound;
            [p moveToPoint:NSMakePoint(r.origin.x + r.size.width * 0.24,
                                       r.origin.y + r.size.height * 0.52)];
            [p lineToPoint:NSMakePoint(r.origin.x + r.size.width * 0.43,
                                       r.origin.y + r.size.height * 0.32)];
            [p lineToPoint:NSMakePoint(r.origin.x + r.size.width * 0.76,
                                       r.origin.y + r.size.height * 0.70)];
            [p stroke];
            break;
        }
        case BadgeWarning: {
            // 感叹号：一根竖条 + 一个点
            CGFloat w = r.size.width * 0.14;
            NSRect bar = NSMakeRect(NSMidX(r) - w / 2,
                                    r.origin.y + r.size.height * 0.38,
                                    w, r.size.height * 0.34);
            [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:w / 2 yRadius:w / 2] fill];
            CGFloat d = w * 1.05;
            NSRect dot = NSMakeRect(NSMidX(r) - d / 2, r.origin.y + r.size.height * 0.20, d, d);
            [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
            break;
        }
        case BadgeError: {
            NSBezierPath *p = [NSBezierPath bezierPath];
            p.lineWidth = MAX(1.0, r.size.width * 0.16);
            p.lineCapStyle = NSLineCapStyleRound;
            CGFloat a = 0.28, b = 0.72;
            [p moveToPoint:NSMakePoint(r.origin.x + r.size.width * a, r.origin.y + r.size.height * a)];
            [p lineToPoint:NSMakePoint(r.origin.x + r.size.width * b, r.origin.y + r.size.height * b)];
            [p moveToPoint:NSMakePoint(r.origin.x + r.size.width * b, r.origin.y + r.size.height * a)];
            [p lineToPoint:NSMakePoint(r.origin.x + r.size.width * a, r.origin.y + r.size.height * b)];
            [p stroke];
            break;
        }
        default: {
            // 无法判定：一根横杠，表示“不知道”，不要暗示任何结论
            CGFloat h = r.size.height * 0.14;
            NSRect bar = NSMakeRect(r.origin.x + r.size.width * 0.28, NSMidY(r) - h / 2,
                                    r.size.width * 0.44, h);
            [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:h / 2 yRadius:h / 2] fill];
            break;
        }
    }
}

static NSImage *source_icon(NSString *src) {
    if (src.length == 0) return nil;
    NSString *ext = src.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"icns"] || [ext isEqualToString:@"png"]) {
        return [[NSImage alloc] initWithContentsOfFile:src];
    }
    // 传的是 .app 时交给 LaunchServices：它知道该怎么把 bundle 变成图标。
    return [[NSWorkspace sharedWorkspace] iconForFile:src];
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
    // 明确清成透明：有些图标源带 alpha，不清会叠在垃圾数据上。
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

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: icon-badger <out.iconset> <ready|warning|error|unknown> [icon-source]\n");
            return 2;
        }
        NSString *outDir = [NSString stringWithUTF8String:argv[1]];
        BadgeState state = parse_state([NSString stringWithUTF8String:argv[2]]);
        NSString *src = argc >= 4 ? [NSString stringWithUTF8String:argv[3]] : @"";

        NSImage *base = source_icon(src);
        if (!base) {
            // 拿不到原图标也得有个能看的图标，否则外壳在访达里是一片空白。
            // 用通用应用图标；iconForContentType: 是 macOS 12+ 的接口，旧的已废弃。
            if (@available(macOS 11.0, *)) {
                base = [[NSWorkspace sharedWorkspace]
                          iconForContentType:[UTType typeWithIdentifier:@"public.application"]];
            }
            if (!base) base = [NSImage imageNamed:NSImageNameApplicationIcon];
        }

        NSError *err = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:outDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&err];
        if (err) {
            fprintf(stderr, "error: cannot create %s\n", outDir.UTF8String);
            return 1;
        }

        // 点数 -> 文件名。iconutil 对名字是严格的，少一个就会失败。
        NSArray<NSNumber *> *points = @[@16, @32, @128, @256, @512];
        for (NSNumber *pt in points) {
            for (int scale = 1; scale <= 2; scale++) {
                size_t px = (size_t)(pt.integerValue * scale);
                NSString *name = scale == 1
                    ? [NSString stringWithFormat:@"icon_%ldx%ld.png", (long)pt.integerValue, (long)pt.integerValue]
                    : [NSString stringWithFormat:@"icon_%ldx%ld@2x.png", (long)pt.integerValue, (long)pt.integerValue];

                NSImage *canvas = [[NSImage alloc] initWithSize:NSMakeSize(px, px)];
                [canvas lockFocus];

                [base drawInRect:NSMakeRect(0, 0, px, px)
                        fromRect:NSZeroRect
                       operation:NSCompositingOperationSourceOver
                        fraction:1.0
                  respectFlipped:NO
                           hints:@{NSImageHintInterpolation: @(NSImageInterpolationHigh)}];

                // 角标缩到右下角，占边长的 42%：够显眼，又不至于盖掉应用自己的辨识度。
                CGFloat d = px * 0.42;
                CGFloat margin = px * 0.02;
                NSRect dot = NSMakeRect(px - d - margin, margin, d, d);

                // 一圈白边让角标在深色/浅色图标上都分得开。
                CGFloat ringWidth = MAX(0.5, px * 0.012);
                NSRect ring = NSInsetRect(dot, -ringWidth, -ringWidth);
                [[NSColor whiteColor] set];
                [[NSBezierPath bezierPathWithOvalInRect:ring] fill];

                [badge_color(state) set];
                [[NSBezierPath bezierPathWithOvalInRect:dot] fill];

                draw_glyph(state, NSInsetRect(dot, d * 0.20, d * 0.20));

                [canvas unlockFocus];

                if (!write_png(canvas, [outDir stringByAppendingPathComponent:name], px)) {
                    fprintf(stderr, "error: cannot write %s\n", name.UTF8String);
                    return 1;
                }
            }
        }

        printf("iconset=%s\n", outDir.UTF8String);
        printf("state=%s\n", argv[2]);
        return 0;
    }
}
