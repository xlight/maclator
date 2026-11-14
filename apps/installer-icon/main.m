// 安装器自己的图标：一个“往托盘里安装”的记号，产出一个完整的 .iconset。
//
//   installer-icon <输出.iconset>
//
// 和 icon-badger 分开的原因：角标是“被安装应用”的语义（就绪/警告/错误/未知），
// 安装器本身没有状态可报，硬套角标配色只会误导用户（design D5 只约束外壳角标）。
//
// 尺寸集与 icon-badger 相同：16/32/128/256/512 × {1x,2x}，缺 512x512@2x 会被 iconutil 拒绝。

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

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

// 一帧图标的画法。所有尺寸共用同一套相对坐标，缩小时不会走形。
static NSImage *render(CGFloat px) {
    NSImage *canvas = [[NSImage alloc] initWithSize:NSMakeSize(px, px)];
    [canvas lockFocus];

    // 底：圆角方块 + 蓝到青的渐变。留白 8% 是 macOS 图标的惯例。
    CGFloat inset = px * 0.08;
    NSRect body = NSMakeRect(inset, inset, px - inset * 2, px - inset * 2);
    CGFloat radius = (px - inset * 2) * 0.225;
    NSBezierPath *plate = [NSBezierPath bezierPathWithRoundedRect:body
                                                         xRadius:radius
                                                         yRadius:radius];
    NSGradient *grad = [[NSGradient alloc]
        initWithStartingColor:[NSColor colorWithSRGBRed:0.24 green:0.47 blue:0.96 alpha:1.0]
                  endingColor:[NSColor colorWithSRGBRed:0.13 green:0.74 blue:0.78 alpha:1.0]];
    [grad drawInBezierPath:plate angle:-90];

    // 前景全部用白色，小尺寸下也认得出来。
    [[NSColor whiteColor] set];

    // 向下的箭头：一条竖杆 + 一个三角头。
    CGFloat cx = px / 2;
    CGFloat shaftW = px * 0.075;
    CGFloat shaftTop = px * 0.70;
    CGFloat shaftBottom = px * 0.46;
    NSRect shaft = NSMakeRect(cx - shaftW / 2, shaftBottom, shaftW, shaftTop - shaftBottom);
    [[NSBezierPath bezierPathWithRoundedRect:shaft xRadius:shaftW / 2 yRadius:shaftW / 2] fill];

    CGFloat headW = px * 0.20;
    CGFloat headH = px * 0.15;
    NSBezierPath *head = [NSBezierPath bezierPath];
    [head moveToPoint:NSMakePoint(cx, shaftBottom - headH * 0.25)];
    [head lineToPoint:NSMakePoint(cx - headW / 2, shaftBottom + headH * 0.55)];
    [head lineToPoint:NSMakePoint(cx + headW / 2, shaftBottom + headH * 0.55)];
    [head closePath];
    [head fill];

    // 托盘：一个开口朝上的 U 形，线条宽度随尺寸缩放。
    CGFloat stroke = MAX(px * 0.055, 1.0);
    CGFloat trayW = px * 0.42;
    CGFloat trayBottom = px * 0.26;
    CGFloat trayTop = px * 0.38;
    NSBezierPath *tray = [NSBezierPath bezierPath];
    [tray moveToPoint:NSMakePoint(cx - trayW / 2, trayTop)];
    [tray lineToPoint:NSMakePoint(cx - trayW / 2, trayBottom)];
    [tray lineToPoint:NSMakePoint(cx + trayW / 2, trayBottom)];
    [tray lineToPoint:NSMakePoint(cx + trayW / 2, trayTop)];
    tray.lineWidth = stroke;
    tray.lineCapStyle = NSLineCapStyleRound;
    tray.lineJoinStyle = NSLineJoinStyleRound;
    [tray stroke];

    [canvas unlockFocus];
    return canvas;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: installer-icon <out.iconset>\n");
            return 2;
        }
        NSString *outDir = [NSString stringWithUTF8String:argv[1]];

        NSError *err = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:outDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&err];
        if (err) {
            fprintf(stderr, "error: cannot create %s\n", outDir.UTF8String);
            return 1;
        }

        NSArray<NSNumber *> *points = @[@16, @32, @128, @256, @512];
        for (NSNumber *pt in points) {
            for (int scale = 1; scale <= 2; scale++) {
                size_t px = (size_t)(pt.integerValue * scale);
                NSString *name = scale == 1
                    ? [NSString stringWithFormat:@"icon_%ldx%ld.png", (long)pt.integerValue, (long)pt.integerValue]
                    : [NSString stringWithFormat:@"icon_%ldx%ld@2x.png", (long)pt.integerValue, (long)pt.integerValue];

                NSImage *frame = render((CGFloat)px);
                if (!write_png(frame, [outDir stringByAppendingPathComponent:name], px)) {
                    fprintf(stderr, "error: cannot write %s\n", name.UTF8String);
                    return 1;
                }
            }
        }

        printf("iconset=%s\n", outDir.UTF8String);
        return 0;
    }
}
