#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

// 0: circle, 1: heart, 2: triple drop, 3: Finansiki. Alpha-only RGBA mask.
// Returns a retained image, or NULL for unsupported shape/size.
CGImageRef LarpCreateIconShapeMask(NSInteger shape, size_t size);
