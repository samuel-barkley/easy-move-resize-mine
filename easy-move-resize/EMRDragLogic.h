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

#endif /* EMRDragLogic_h */
