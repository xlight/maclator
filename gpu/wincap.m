// wincap.m — capture an onscreen window by ID to a PNG (ObjC, proper API usage).
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc < 3) { printf("usage: wincap WID out.png\n"); return 1; }
    uint32_t wid = (uint32_t)strtoul(argv[1], NULL, 10);
    CGImageRef img = CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow, wid, kCGWindowImageBoundsIgnoreFraming);
    if (!img) { printf("FAIL capture\n"); return 2; }
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (![png writeToFile:@(argv[2]) atomically:YES]) { printf("FAIL write\n"); return 3; }
    printf("OK %ux%u -> %s\n", (unsigned)CGImageGetWidth(img), (unsigned)CGImageGetHeight(img), argv[2]);
    return 0;
}
