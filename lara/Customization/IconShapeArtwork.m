#import "IconShapeArtwork.h"
#import <math.h>

CGImageRef LarpCreateIconShapeMask(NSInteger shape, size_t size) {
    if ((shape < 0 || shape > 3) || size < 16 || size > 1024) return NULL;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, size, size, 8, size * 4,
        colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!context) return NULL;
    CGContextScaleCTM(context, size, size);
    CGContextTranslateCTM(context, 0, 1);
    CGContextScaleCTM(context, 1, -1);
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    if (shape == 0) {
        CGContextFillEllipseInRect(context, CGRectMake(.01, .01, .98, .98));
    } else if (shape == 1) {
        // Draw in top-left coordinates so the exported heart points down.
        CGContextMoveToPoint(context, .5, .94);
        CGContextAddCurveToPoint(context, .39, .84, .06, .60, .06, .32);
        CGContextAddCurveToPoint(context, .06, .08, .36, .01, .5, .23);
        CGContextAddCurveToPoint(context, .64, .01, .94, .08, .94, .32);
        CGContextAddCurveToPoint(context, .94, .60, .61, .84, .5, .94);
        CGContextClosePath(context);
        CGContextFillPath(context);
    } else if (shape == 2) {
        // A clean, symmetric triple-drop silhouette: a tall rounded drop flowing
        // into two lower lobes with a soft centered notch.
        CGContextMoveToPoint(context, .50, .035);
        CGContextAddCurveToPoint(context, .40, .045, .33, .15, .33, .25);
        CGContextAddCurveToPoint(context, .33, .30, .35, .33, .39, .33);
        CGContextAddLineToPoint(context, .39, .69);
        CGContextAddLineToPoint(context, .61, .69);
        CGContextAddLineToPoint(context, .61, .33);
        CGContextAddCurveToPoint(context, .65, .33, .67, .30, .67, .25);
        CGContextAddCurveToPoint(context, .67, .15, .60, .045, .50, .035);
        CGContextClosePath(context);
        CGContextFillPath(context);
        CGContextFillEllipseInRect(context, CGRectMake(.19, .67, .32, .32));
        CGContextFillEllipseInRect(context, CGRectMake(.49, .67, .32, .32));
        CGContextFillRect(context, CGRectMake(.35, .67, .30, .15));
    } else {
        // The reference is three broad crossed bars, not six radial wedges.
        // Rounded outer corners and the bar intersections form its deep notches.
        for (int bar = -1; bar <= 1; bar++) {
            CGContextSaveGState(context);
            CGContextTranslateCTM(context, .5, .5);
            CGContextRotateCTM(context, bar * (CGFloat)M_PI / 3.0);
            CGFloat halfLength = bar == 0 ? .50 : .49;
            CGPathRef arm = CGPathCreateWithRoundedRect(
                CGRectMake(-.135, -halfLength, .27, 2 * halfLength), .012, .012, NULL);
            CGContextAddPath(context, arm);
            CGContextFillPath(context);
            CGPathRelease(arm);
            CGContextRestoreGState(context);
        }

        // The staff and snake are openings in the mask: icon artwork remains
        // visible only around them. Coordinates follow the supplied reference.
        CGContextSetBlendMode(context, kCGBlendModeClear);
        CGContextFillEllipseInRect(context, CGRectMake(.469, .198, .068, .075));
        CGContextMoveToPoint(context, .476, .238);
        CGContextAddLineToPoint(context, .530, .238);
        CGContextAddLineToPoint(context, .517, .824);
        CGContextAddLineToPoint(context, .503, .875);
        CGContextAddLineToPoint(context, .490, .824);
        CGContextClosePath(context);
        CGContextFillPath(context);

        // Broad hooked head and the first turn around the staff.
        CGContextMoveToPoint(context, .557, .266);
        CGContextAddCurveToPoint(context, .608, .260, .629, .290, .612, .323);
        CGContextAddCurveToPoint(context, .600, .346, .571, .350, .548, .342);
        CGContextAddLineToPoint(context, .487, .337);
        CGContextAddCurveToPoint(context, .457, .336, .442, .354, .443, .390);
        CGContextAddCurveToPoint(context, .444, .431, .475, .452, .506, .468);
        CGContextAddLineToPoint(context, .489, .507);
        CGContextAddCurveToPoint(context, .427, .483, .392, .436, .391, .380);
        CGContextAddCurveToPoint(context, .390, .322, .429, .277, .482, .263);
        CGContextAddCurveToPoint(context, .509, .256, .538, .258, .557, .266);
        CGContextClosePath(context);
        CGContextFillPath(context);

        // One tapered lower ribbon crosses behind and in front of the staff.
        CGContextMoveToPoint(context, .491, .459);
        CGContextAddCurveToPoint(context, .558, .485, .587, .532, .558, .585);
        CGContextAddCurveToPoint(context, .538, .624, .481, .650, .480, .686);
        CGContextAddCurveToPoint(context, .479, .716, .543, .732, .545, .766);
        CGContextAddCurveToPoint(context, .548, .799, .508, .827, .508, .858);
        CGContextAddLineToPoint(context, .493, .866);
        CGContextAddCurveToPoint(context, .487, .828, .521, .791, .511, .770);
        CGContextAddCurveToPoint(context, .500, .743, .449, .734, .448, .698);
        CGContextAddCurveToPoint(context, .445, .657, .482, .615, .520, .566);
        CGContextAddCurveToPoint(context, .544, .535, .536, .513, .487, .500);
        CGContextClosePath(context);
        CGContextFillPath(context);

        // The dark eye in the reference keeps the icon's original pixels.
        CGContextSetBlendMode(context, kCGBlendModeNormal);
        CGContextFillEllipseInRect(context, CGRectMake(.565, .290, .013, .013));
    }
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return image;
}
