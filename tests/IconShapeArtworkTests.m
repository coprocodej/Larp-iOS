#import "../lara/Customization/IconShapeArtwork.h"
#import <ImageIO/ImageIO.h>
#import <assert.h>

static unsigned alpha(NSData *data, size_t width, size_t x, size_t y) {
    return ((const uint8_t *)data.bytes)[(y * width + x) * 4 + 3];
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        for (NSInteger shape = 0; shape <= 3; shape++) {
            for (size_t size = 64; size <= 256; size *= 2) {
                CGImageRef image = LarpCreateIconShapeMask(shape, size);
                assert(image && CGImageGetWidth(image) == size && CGImageGetHeight(image) == size);
                assert(CGImageGetBitsPerPixel(image) == 32);
                NSData *data = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(image)));
                assert(alpha(data, size, 0, 0) == 0);
                assert(alpha(data, size, size - 1, 0) == 0);
                assert(alpha(data, size, 0, size - 1) == 0);
                assert(alpha(data, size, size - 1, size - 1) == 0);
                assert(alpha(data, size, size / 2, size / 2) == (shape == 3 ? 0 : 255));
                double total = 0;
                unsigned antialiased = 0;
                for (size_t y = 0; y < size; y++) for (size_t x = 0; x < size; x++) {
                    unsigned left = alpha(data, size, x, y);
                    unsigned right = alpha(data, size, size - 1 - x, y);
                    // Triple Drop uses integer-aligned vertical edges; allow its
                    // CoreGraphics edge rasterization to differ by a pixel.
                    if (shape == 0 || shape == 1) assert(abs((int)left - (int)right) <= 4);
                    total += left / 255.0;
                    if (left > 0 && left < 255) antialiased++;
                }
                assert(antialiased > size / 2);
                double coverage = total / (size * size);
                assert(shape == 0 ? coverage > .73 && coverage < .79 :
                       (shape == 1 ? coverage > .45 && coverage < .68 :
                       (shape == 2 ? coverage > .25 && coverage < .50 : coverage > .40 && coverage < .68)));
                if (shape == 1) {
                    // A heart has a notch at the top center, two upper lobes,
                    // and a narrow centered bottom tip (not upside down).
                    assert(alpha(data, size, size / 2, size / 10) == 0);
                    assert(alpha(data, size, size / 4, size / 5) > 240);
                    assert(alpha(data, size, size / 2, size * 9 / 10) > 200);
                    assert(alpha(data, size, size / 4, size * 9 / 10) == 0);
                }
                if (shape == 2) {
                    assert(alpha(data, size, size / 2, size / 20) > 180);
                    assert(alpha(data, size, size / 2, size - 1) == 0);
                    assert(alpha(data, size, size * 35 / 100, size * 83 / 100) > 180);
                    assert(alpha(data, size, size * 65 / 100, size * 83 / 100) > 180);
                }
                if (shape == 3) {
                    // The ray tips flare outward and the gaps end in sharp V's.
                    assert(alpha(data, size, size / 2, size / 20) > 180);
                    assert(alpha(data, size, size / 2, size * 19 / 20) > 180);
                    assert(alpha(data, size, size * 82 / 100, size * 32 / 100) > 180);
                    assert(alpha(data, size, size * 18 / 100, size * 32 / 100) > 180);
                    assert(alpha(data, size, size * 73 / 100, size * 12 / 100) == 0);
                    assert(alpha(data, size, size / 10, size / 2) == 0);
                    assert(alpha(data, size, size * 75 / 100, size / 2) > 180);
                    assert(alpha(data, size, size * 80 / 100, size / 2) == 0);
                    // The head and staff are fully clear in their broad sections.
                    assert(alpha(data, size, size / 2, size * 23 / 100) == 0);
                    assert(alpha(data, size, size / 2, size * 75 / 100) == 0);
                    // The tapered tip is subpixel wide at 64 px, so its edge
                    // is antialiased rather than necessarily fully transparent.
                    assert(alpha(data, size, size / 2, size * 85 / 100) < 180);
                }
                if (argc > 1 && size == 256) {
                    NSString *filename = shape == 0 ? @"circle-mask.png" : (shape == 1 ? @"heart-mask.png" : (shape == 2 ? @"triple-drop-mask.png" : @"finansiki-mask.png"));
                    NSString *path = [@(argv[1]) stringByAppendingPathComponent:filename];
                    CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
                    assert(destination);
                    CGImageDestinationAddImage(destination, image, NULL);
                    assert(CGImageDestinationFinalize(destination));
                    CFRelease(destination);
                }
                CGImageRelease(image);
            }
        }
        assert(!LarpCreateIconShapeMask(-1, 256));
        assert(!LarpCreateIconShapeMask(4, 256));
        assert(!LarpCreateIconShapeMask(0, 0));
        assert(!LarpCreateIconShapeMask(1, 2048));
        puts("Icon shapes passed: 12 masks, transparent snake cutout, antialiasing and invalid-input bounds.");
    }
    return 0;
}
