#import <Foundation/Foundation.h>

enum ResizeDirectionX {
    right,
    left,
    noX
};

enum ResizeSectionY {
    top,
    bottom,
    noY
};

struct ResizeSection {
    enum ResizeDirectionX xResizeDirection;
    enum ResizeSectionY yResizeDirection;
};

// What the current mouse-down → mouse-up session is doing
enum EMRDragMode {
    EMRDragModeNone,
    EMRDragModeAXMove,      // move by setting the window position through Accessibility
    EMRDragModeNativeMove,  // move by rewriting the events into a title-bar drag the window server performs
    EMRDragModeResize
};

@interface EMRMoveResize : NSObject {
    CFMachPortRef _eventTap;
    CFRunLoopSourceRef _runLoopSource;
    struct ResizeSection _resizeSection;
    AXUIElementRef _window;
    CFTimeInterval _tracking;
    NSPoint _wndPosition;
    NSSize _wndSize;
}

+ (id) instance;

@property CFMachPortRef eventTap;
@property CFRunLoopSourceRef runLoopSource;
@property struct ResizeSection resizeSection;
@property AXUIElementRef window;
@property CFTimeInterval tracking;
@property NSPoint wndPosition;
@property NSSize wndSize;
@property enum EMRDragMode dragMode;
// Native move: title-bar grab point minus the real click point
@property CGPoint grabOffset;
// Native move: where the real pointer is, tracked from event deltas
@property CGPoint virtualCursor;
// Native move: a snap-key press was reported to the system as ⌥ and has not been released yet
@property BOOL snapRemapDown;
// Snap zones: the zone the pointer currently selects, and the window frame it stands for
@property int snapZone;
@property CGRect snapFrame;

@end
