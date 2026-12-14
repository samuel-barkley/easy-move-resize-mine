#import <Cocoa/Cocoa.h>

// A translucent, click-through preview of where a dragged window will snap to, drawn above other windows on
// every Space. Frames are in global display coordinates (top-left origin, as used by CGEvent/Accessibility).
@interface EMRSnapOverlay : NSObject

- (void)showFrame:(CGRect)frame;
- (void)hide;

@end
