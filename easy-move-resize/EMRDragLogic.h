// Pure helpers for the event-tap logic: modifier matching, flag rewriting for native (window-server)
// drags and title-bar grab point candidates. Kept free of AppKit/AX so they can be unit tested.
#ifndef EMRDragLogic_h
#define EMRDragLogic_h

#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include <stdbool.h>

#define EMR_ALL_MODIFIERS_MASK (kCGEventFlagMaskShift | kCGEventFlagMaskCommand | kCGEventFlagMaskAlphaShift \
    | kCGEventFlagMaskAlternate | kCGEventFlagMaskControl | kCGEventFlagMaskSecondaryFn)

// Stored in kCGEventSourceUserData of events we post ourselves, so our own tap lets them through untouched.
#define EMR_SYNTHETIC_EVENT_MARKER 0x454D52 // "EMR"

// Virtual key codes of the modifier keys (HIToolbox/Events.h kVK_*)
#define EMR_KEYCODE_COMMAND 55
#define EMR_KEYCODE_SHIFT 56
#define EMR_KEYCODE_OPTION 58
#define EMR_KEYCODE_CONTROL 59
#define EMR_KEYCODE_RIGHT_SHIFT 60
#define EMR_KEYCODE_RIGHT_OPTION 61
#define EMR_KEYCODE_RIGHT_CONTROL 62
#define EMR_KEYCODE_FUNCTION 63
#define EMR_KEYCODE_RIGHT_COMMAND 54

// Title bar probing for native drags: how far below the window's top edge we grab it (clear of the top
// resize edge, inside both plain title bars and unified toolbars), and how far from the left/right edges
// (clear of the traffic lights and edge resize zones).
#define EMR_TITLE_BAR_PROBE_Y 12.0
#define EMR_TITLE_BAR_SIDE_INSET 90.0
#define EMR_TITLE_BAR_MAX_CANDIDATES 6

// Does a mouse-down carrying `flags` trigger us? All `trigger` modifiers must be held, and no other
// modifier except those in `allowedExtra`.
static inline bool EMRModifiersMatch(CGEventFlags flags, CGEventFlags trigger, CGEventFlags allowedExtra) {
    if (trigger == 0) {
        return false;
    }
    if ((flags & trigger) != trigger) {
        return false;
    }
    CGEventFlags ignored = (EMR_ALL_MODIFIERS_MASK ^ trigger) & ~allowedExtra;
    return (flags & ignored) == 0;
}

// Left/right specific (device dependent) bits that accompany a device independent modifier flag.
static inline CGEventFlags EMRDeviceBitsForMask(CGEventFlags mask) {
    CGEventFlags bits = 0;
    if (mask & kCGEventFlagMaskShift) bits |= NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK;
    if (mask & kCGEventFlagMaskControl) bits |= NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK;
    if (mask & kCGEventFlagMaskAlternate) bits |= NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK;
    if (mask & kCGEventFlagMaskCommand) bits |= NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK;
    return bits;
}

static inline CGEventFlags EMRClearModifiers(CGEventFlags flags, CGEventFlags mask) {
    return flags & ~(mask | EMRDeviceBitsForMask(mask));
}

// If the snap key is held, report it as ⌥ (macOS's tiling key) instead. No-op when the snap key is ⌥ or unset.
static inline CGEventFlags EMRRemapSnapKey(CGEventFlags flags, CGEventFlags snapMask) {
    if (snapMask == 0 || snapMask == kCGEventFlagMaskAlternate || (flags & snapMask) == 0) {
        return flags;
    }
    return EMRClearModifiers(flags, snapMask) | kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK;
}

// Flags for mouse events we hand to the window server during a native drag: the trigger combo is removed
// (so it can't change what the drag means) and the snap key is reported as ⌥.
static inline CGEventFlags EMRNativeDragFlags(CGEventFlags flags, CGEventFlags trigger, CGEventFlags snapMask) {
    return EMRRemapSnapKey(EMRClearModifiers(flags, trigger), snapMask);
}

// Is `keycode` (from a kCGEventFlagsChanged event) the physical key for the modifier in `mask`?
static inline bool EMRKeycodeIsModifier(int64_t keycode, CGEventFlags mask) {
    switch (keycode) {
        case EMR_KEYCODE_SHIFT:
        case EMR_KEYCODE_RIGHT_SHIFT:
            return (mask & kCGEventFlagMaskShift) != 0;
        case EMR_KEYCODE_CONTROL:
        case EMR_KEYCODE_RIGHT_CONTROL:
            return (mask & kCGEventFlagMaskControl) != 0;
        case EMR_KEYCODE_OPTION:
        case EMR_KEYCODE_RIGHT_OPTION:
            return (mask & kCGEventFlagMaskAlternate) != 0;
        case EMR_KEYCODE_COMMAND:
        case EMR_KEYCODE_RIGHT_COMMAND:
            return (mask & kCGEventFlagMaskCommand) != 0;
        case EMR_KEYCODE_FUNCTION:
            return (mask & kCGEventFlagMaskSecondaryFn) != 0;
        default:
            return false;
    }
}

// Candidate x positions (best first) along a window's title bar for starting a native drag. The first
// candidate keeps the click's x so screen-edge tiling lines up with the pointer. Returns the count
// written to `out` (at most EMR_TITLE_BAR_MAX_CANDIDATES).
static inline int EMRTitleBarCandidateXs(CGRect frame, CGFloat clickX, CGFloat inset, CGFloat *out) {
    CGFloat minX = CGRectGetMinX(frame);
    CGFloat maxX = CGRectGetMaxX(frame);
    CGFloat width = CGRectGetWidth(frame);
    if (width <= 2 * inset) {
        out[0] = CGRectGetMidX(frame);
        return 1;
    }
    CGFloat lo = minX + inset;
    CGFloat hi = maxX - inset;
    CGFloat wanted[EMR_TITLE_BAR_MAX_CANDIDATES] = {
        clickX < lo ? lo : (clickX > hi ? hi : clickX),
        CGRectGetMidX(frame),
        lo,
        hi,
        minX + width / 4,
        minX + 3 * width / 4,
    };
    int count = 0;
    for (int i = 0; i < EMR_TITLE_BAR_MAX_CANDIDATES; i++) {
        CGFloat x = wanted[i] < lo ? lo : (wanted[i] > hi ? hi : wanted[i]);
        bool duplicate = false;
        for (int j = 0; j < count; j++) {
            if (x - out[j] < 1 && out[j] - x < 1) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) {
            out[count++] = x;
        }
    }
    return count;
}

static inline bool EMRStringIsOneOf(CFStringRef value, const CFStringRef *list, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (CFStringCompare(value, list[i], 0) == kCFCompareEqualTo) {
            return true;
        }
    }
    return false;
}

// Accessibility roles under the title bar that a press would act on instead of dragging the window: controls,
// text, tabs, list/table rows, images (e.g. a document proxy icon), splitters and web content.
static inline bool EMRRoleBlocksTitleBarDrag(CFStringRef role) {
    static const CFStringRef blocking[] = {
        CFSTR("AXButton"), CFSTR("AXCheckBox"), CFSTR("AXRadioButton"), CFSTR("AXRadioGroup"),
        CFSTR("AXPopUpButton"), CFSTR("AXMenuButton"), CFSTR("AXComboBox"), CFSTR("AXDisclosureTriangle"),
        CFSTR("AXTextField"), CFSTR("AXTextArea"), CFSTR("AXDateField"), CFSTR("AXTimeField"),
        CFSTR("AXSlider"), CFSTR("AXIncrementor"), CFSTR("AXValueIndicator"), CFSTR("AXLevelIndicator"),
        CFSTR("AXColorWell"), CFSTR("AXTabGroup"), CFSTR("AXLink"), CFSTR("AXImage"), CFSTR("AXWebArea"),
        CFSTR("AXList"), CFSTR("AXRow"), CFSTR("AXCell"), CFSTR("AXOutline"), CFSTR("AXTable"), CFSTR("AXBrowser"),
        CFSTR("AXScrollBar"), CFSTR("AXSplitter"), CFSTR("AXHandle"), CFSTR("AXMenuBar"), CFSTR("AXMenuItem"),
        CFSTR("AXMenuBarItem"),
    };
    return EMRStringIsOneOf(role, blocking, sizeof(blocking) / sizeof(*blocking));
}

// Is `action` something a press could trigger? Actions every element/window has (raise, context menu,
// scroll into view, show UI) don't count.
static inline bool EMRActionIsInteractive(CFStringRef action) {
    static const CFStringRef passive[] = {
        CFSTR("AXRaise"), CFSTR("AXShowMenu"), CFSTR("AXScrollToVisible"), CFSTR("AXShowDefaultUI"),
        CFSTR("AXShowAlternateUI"),
    };
    return !EMRStringIsOneOf(action, passive, sizeof(passive) / sizeof(*passive));
}

// MARK: Snap zones (our own, pointer-based snapping)

typedef enum {
    EMRSnapZoneNone = 0,
    EMRSnapZoneLeftHalf,
    EMRSnapZoneRightHalf,
    EMRSnapZoneTopLeft,
    EMRSnapZoneTopRight,
    EMRSnapZoneBottomLeft,
    EMRSnapZoneBottomRight,
    EMRSnapZoneFill,
} EMRSnapZone;

// Edges of a display with no other display beyond them, i.e. edges the pointer gets pinned against.
enum {
    EMREdgeLeft = 1 << 0,
    EMREdgeRight = 1 << 1,
    EMREdgeTop = 1 << 2,
    EMREdgeBottom = 1 << 3,
};

// How close (px) the pointer has to be to an outer edge to count as pushed against it
#define EMR_SNAP_EDGE_THRESHOLD 5.0
// Size of the corner regions, as a fraction of the display (with a minimum in px)
#define EMR_SNAP_CORNER_FRACTION 0.12
#define EMR_SNAP_CORNER_MIN 60.0

// Which zone the pointer `p` selects on the display with bounds `display` (global, top-left origin):
// - pushed against an outer edge: left/right edge → half (quarter near its ends), top edge → fill
//   (quarter near its ends), bottom edge → quarter near its ends;
// - additionally, with the snap key held: the corner regions → quarters, the menu bar area → fill, and anywhere
//   else the left/right half of the display → that half, without having to reach the edges.
static inline EMRSnapZone EMRSnapZoneForPointer(CGPoint p, CGRect display, CGFloat menuBarHeight,
                                                unsigned outerEdges, bool snapKeyHeld) {
    if (!CGRectContainsPoint(display, p)) {
        return EMRSnapZoneNone;
    }
    CGFloat toLeft = p.x - CGRectGetMinX(display);
    CGFloat toRight = CGRectGetMaxX(display) - p.x;
    CGFloat toTop = p.y - CGRectGetMinY(display);
    CGFloat toBottom = CGRectGetMaxY(display) - p.y;
    CGFloat cornerX = CGRectGetWidth(display) * EMR_SNAP_CORNER_FRACTION;
    CGFloat cornerY = CGRectGetHeight(display) * EMR_SNAP_CORNER_FRACTION;
    if (cornerX < EMR_SNAP_CORNER_MIN) cornerX = EMR_SNAP_CORNER_MIN;
    if (cornerY < EMR_SNAP_CORNER_MIN) cornerY = EMR_SNAP_CORNER_MIN;

    // the max edges are exclusive: a pointer pinned to the right/bottom edge sits 1px inside them
    bool atLeft = (outerEdges & EMREdgeLeft) && toLeft <= EMR_SNAP_EDGE_THRESHOLD;
    bool atRight = (outerEdges & EMREdgeRight) && toRight <= EMR_SNAP_EDGE_THRESHOLD + 1;
    bool atTop = (outerEdges & EMREdgeTop) && toTop <= EMR_SNAP_EDGE_THRESHOLD;
    bool atBottom = (outerEdges & EMREdgeBottom) && toBottom <= EMR_SNAP_EDGE_THRESHOLD + 1;
    bool nearLeft = toLeft <= cornerX;
    bool nearRight = toRight <= cornerX;
    bool nearTop = toTop <= cornerY;
    bool nearBottom = toBottom <= cornerY;

    if (atLeft || atRight) {
        if (nearTop) return atLeft ? EMRSnapZoneTopLeft : EMRSnapZoneTopRight;
        if (nearBottom) return atLeft ? EMRSnapZoneBottomLeft : EMRSnapZoneBottomRight;
        return atLeft ? EMRSnapZoneLeftHalf : EMRSnapZoneRightHalf;
    }
    if (atTop) {
        if (nearLeft) return EMRSnapZoneTopLeft;
        if (nearRight) return EMRSnapZoneTopRight;
        return EMRSnapZoneFill;
    }
    if (atBottom) {
        if (nearLeft) return EMRSnapZoneBottomLeft;
        if (nearRight) return EMRSnapZoneBottomRight;
        return EMRSnapZoneNone;
    }

    if (!snapKeyHeld) {
        return EMRSnapZoneNone;
    }
    if (nearTop && nearLeft) return EMRSnapZoneTopLeft;
    if (nearTop && nearRight) return EMRSnapZoneTopRight;
    if (nearBottom && nearLeft) return EMRSnapZoneBottomLeft;
    if (nearBottom && nearRight) return EMRSnapZoneBottomRight;
    if (toTop <= (menuBarHeight > EMR_SNAP_EDGE_THRESHOLD ? menuBarHeight : EMR_SNAP_EDGE_THRESHOLD)) {
        return EMRSnapZoneFill;
    }
    // everything else is a half, split at the center, so there is always a zone while the snap key is held
    return toLeft < CGRectGetWidth(display) / 2 ? EMRSnapZoneLeftHalf : EMRSnapZoneRightHalf;
}

// The window frame for `zone` within `visible` (the display's usable area: no menu bar or Dock, top-left origin).
// Halves split on whole pixels so neighbouring zones meet without a gap. CGRectNull for EMRSnapZoneNone.
static inline CGRect EMRSnapZoneFrame(EMRSnapZone zone, CGRect visible) {
    CGFloat x = CGRectGetMinX(visible);
    CGFloat y = CGRectGetMinY(visible);
    CGFloat w = CGRectGetWidth(visible);
    CGFloat h = CGRectGetHeight(visible);
    CGFloat leftW = (CGFloat) (long) (w / 2);
    CGFloat topH = (CGFloat) (long) (h / 2);
    switch (zone) {
        case EMRSnapZoneLeftHalf: return CGRectMake(x, y, leftW, h);
        case EMRSnapZoneRightHalf: return CGRectMake(x + leftW, y, w - leftW, h);
        case EMRSnapZoneTopLeft: return CGRectMake(x, y, leftW, topH);
        case EMRSnapZoneTopRight: return CGRectMake(x + leftW, y, w - leftW, topH);
        case EMRSnapZoneBottomLeft: return CGRectMake(x, y + topH, leftW, h - topH);
        case EMRSnapZoneBottomRight: return CGRectMake(x + leftW, y + topH, w - leftW, h - topH);
        case EMRSnapZoneFill: return visible;
        case EMRSnapZoneNone:
        default:
            return CGRectNull;
    }
}

// Convert a rect between AppKit screen coordinates (bottom-left origin) and global display coordinates
// (top-left origin, as used by CGEvent/Accessibility); `primaryHeight` is the height of the primary screen.
// The conversion is its own inverse.
static inline CGRect EMRFlipRect(CGRect rect, CGFloat primaryHeight) {
    return CGRectMake(rect.origin.x, primaryHeight - CGRectGetMaxY(rect), rect.size.width, rect.size.height);
}

#endif /* EMRDragLogic_h */
