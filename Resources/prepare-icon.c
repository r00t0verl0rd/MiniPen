/* Build-only utility. No additional runtime dependencies. */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <stdio.h>
#include <string.h>

static CFURLRef file_url(const char *path) {
    return CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path,
                                                   (CFIndex)strlen(path), false);
}

int main(int argc, char **argv) {
    if (argc != 3) return 1;
    CFURLRef input = file_url(argv[1]), output = file_url(argv[2]);
    CGImageSourceRef source = input ? CGImageSourceCreateWithURL(input, NULL) : NULL;
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    CGImageRef crop = NULL, artwork = NULL, icon = NULL;
    CGColorSpaceRef color = NULL;
    CGContextRef flat = NULL, canvas = NULL;
    CGPathRef shape = NULL;
    CGImageDestinationRef dest = NULL;
    int status = 1;

    if (!image || !output || CGImageGetWidth(image) != 256 ||
        CGImageGetHeight(image) != 256) goto done;

    /* Measured on the bundled 256px PNG: this crop retains the pen and
       stroke while excluding the old transparent/glossy outer border. */
    crop = CGImageCreateWithImageInRect(image, CGRectMake(35, 36, 180, 180));
    color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!crop || !color) goto done;

    /* Flatten the background before masking, so the new shape has a solid
       interior and no alpha seam from the previous rounded tile. */
    flat = CGBitmapContextCreate(NULL, 180, 180, 8, 0, color,
                                 kCGImageAlphaNoneSkipLast);
    if (!flat) goto done;
    CGContextSetRGBFillColor(flat, 0.09, 0.07, 0.08, 1);
    CGContextFillRect(flat, CGRectMake(0, 0, 180, 180));
    CGContextDrawImage(flat, CGRectMake(0, 0, 180, 180), crop);
    artwork = CGBitmapContextCreateImage(flat);

    /* Standard legacy macOS icon grid: 824pt body on a 1024px canvas,
       equal 100px margins and a 22.5% corner radius. No baked shadow. */
    canvas = CGBitmapContextCreate(NULL, 1024, 1024, 8, 0, color,
                                   kCGImageAlphaPremultipliedLast);
    const CGRect bounds = CGRectMake(100, 100, 824, 824);
    shape = CGPathCreateWithRoundedRect(bounds, 185.4, 185.4, NULL);
    if (!artwork || !canvas || !shape) goto done;
    CGContextClearRect(canvas, CGRectMake(0, 0, 1024, 1024));
    CGContextSetShouldAntialias(canvas, true);
    CGContextSetInterpolationQuality(canvas, kCGInterpolationHigh);
    CGContextAddPath(canvas, shape);
    CGContextClip(canvas);
    CGContextDrawImage(canvas, bounds, artwork);
    icon = CGBitmapContextCreateImage(canvas);
    dest = CGImageDestinationCreateWithURL(output, CFSTR("public.png"), 1, NULL);
    if (!icon || !dest) goto done;
    CGImageDestinationAddImage(dest, icon, NULL);
    status = CGImageDestinationFinalize(dest) ? 0 : 1;

done:
    if (dest) CFRelease(dest);
    if (icon) CGImageRelease(icon);
    if (shape) CGPathRelease(shape);
    if (canvas) CGContextRelease(canvas);
    if (artwork) CGImageRelease(artwork);
    if (flat) CGContextRelease(flat);
    if (color) CGColorSpaceRelease(color);
    if (crop) CGImageRelease(crop);
    if (image) CGImageRelease(image);
    if (source) CFRelease(source);
    if (input) CFRelease(input);
    if (output) CFRelease(output);
    if (status) fputs("Could not prepare MiniPen app icon.\n", stderr);
    return status;
}
