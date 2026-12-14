#import "EMRSnapOverlay.h"
#import "EMRDragLogic.h"

// Gap between the zone and the preview, so the preview reads as an outline of the target area
#define EMR_OVERLAY_INSET 6.0
#define EMR_OVERLAY_CORNER_RADIUS 12.0
#define EMR_OVERLAY_ANIMATION_DURATION 0.12

@implementation EMRSnapOverlay {
    NSPanel *panel;
    BOOL visible;
}

- (NSPanel *)panel {
    if (panel == nil) {
        panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                             backing:NSBackingStoreBuffered
                                               defer:YES];
        [panel setOpaque:NO];
        [panel setBackgroundColor:[NSColor clearColor]];
        [panel setHasShadow:NO];
        [panel setIgnoresMouseEvents:YES];
        [panel setHidesOnDeactivate:NO];
        [panel setReleasedWhenClosed:NO];
        [panel setLevel:NSFloatingWindowLevel];
        [panel setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces
                                     | NSWindowCollectionBehaviorStationary
                                     | NSWindowCollectionBehaviorIgnoresCycle
                                     | NSWindowCollectionBehaviorFullScreenAuxiliary];

        NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        [content setWantsLayer:YES];
        CALayer *layer = [content layer];
        layer.cornerRadius = EMR_OVERLAY_CORNER_RADIUS;
        layer.backgroundColor = [[NSColor colorWithWhite:1.0 alpha:0.18] CGColor];
        layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.65] CGColor];
        layer.borderWidth = 1.5;
        [panel setContentView:content];
    }
    return panel;
}

- (void)showFrame:(CGRect)frame {
    CGFloat primaryHeight = NSHeight([[[NSScreen screens] firstObject] frame]);
    NSRect target = NSInsetRect(NSRectFromCGRect(EMRFlipRect(frame, primaryHeight)),
                                EMR_OVERLAY_INSET, EMR_OVERLAY_INSET);
    NSPanel *overlay = [self panel];

    if (!visible) {
        visible = YES;
        [overlay setAlphaValue:0];
        [overlay setFrame:target display:NO];
        [overlay orderFrontRegardless];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = EMR_OVERLAY_ANIMATION_DURATION;
            [[overlay animator] setAlphaValue:1];
        } completionHandler:nil];
    } else if (!NSEqualRects([overlay frame], target)) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = EMR_OVERLAY_ANIMATION_DURATION;
            [[overlay animator] setFrame:target display:YES];
        } completionHandler:nil];
    }
}

- (void)hide {
    if (!visible) return;
    visible = NO;
    NSPanel *overlay = [self panel];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = EMR_OVERLAY_ANIMATION_DURATION;
        [[overlay animator] setAlphaValue:0];
    } completionHandler:^{
        // a new preview may have been shown while fading out
        if (!self->visible) {
            [overlay orderOut:nil];
        }
    }];
}

@end
