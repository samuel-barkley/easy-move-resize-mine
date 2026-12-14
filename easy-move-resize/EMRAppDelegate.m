#import "EMRAppDelegate.h"
#import "EMRDragLogic.h"
#import "EMRMoveResize.h"
#import "EMRPreferences.h"
#import "EMRSnapOverlay.h"
#import <os/log.h>

/* Return the minimum refresh interval (1/refresh rate) across all screens. If the user
 * is on a version of MacOS < 12.0 then 60hz refresh rate is assumed. */
float getMinRefreshInterval(void) {
    float minInterval = 1.0 / 60;
    for (unsigned i=0; i<NSScreen.screens.count; ++i) {
        if (@available(macOS 12.0, *)) {
            minInterval = MIN(minInterval, NSScreen.screens[i].minimumRefreshInterval);
        }
    }
    return minInterval;
}

@implementation EMRAppDelegate {
    EMRPreferences *preferences;
    EMRSnapOverlay *snapOverlay;
}

- (id) init  {
    self = [super init];
    if (self) {
        NSUserDefaults *userDefaults = [[NSUserDefaults alloc] initWithSuiteName:@"userPrefs"];
        preferences = [[EMRPreferences alloc] initWithUserDefaults:userDefaults];

        // Window move and resize based on minimum refresh interval across all screens
        const float refreshRate = getMinRefreshInterval();
        self.moveFilterInterval = refreshRate;
        self.resizeFilterInterval = refreshRate;
    }
    return self;
}

static bool pointIsOnDisplay(CGPoint point) {
    uint32_t displayCount = 0;
    return CGGetDisplaysWithPoint(point, 0, NULL, &displayCount) == kCGErrorSuccess && displayCount > 0;
}

// Move from `from` towards `to` without leaving the displays: at a screen edge, keep the movement along the edge.
static CGPoint moveWithinDisplays(CGPoint from, CGPoint to) {
    if (pointIsOnDisplay(to)) return to;
    CGPoint xOnly = CGPointMake(to.x, from.y);
    if (pointIsOnDisplay(xOnly)) return xOnly;
    CGPoint yOnly = CGPointMake(from.x, to.y);
    if (pointIsOnDisplay(yOnly)) return yOnly;
    return from;
}

static NSString* copyStringAttribute(AXUIElementRef element, NSString *attribute) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, (__bridge CFStringRef)attribute, &value) != kAXErrorSuccess || value == NULL) {
        return nil;
    }
    if (CFGetTypeID(value) != CFStringGetTypeID()) {
        CFRelease(value);
        return nil;
    }
    return CFBridgingRelease(value);
}

static bool elementBelongsToWindow(AXUIElementRef element, AXUIElementRef window) {
    if (CFEqual(element, window)) return true;
    CFTypeRef elementWindow = NULL;
    bool belongs = AXUIElementCopyAttributeValue(element, (__bridge CFStringRef)NSAccessibilityWindowAttribute, &elementWindow) == kAXErrorSuccess
        && elementWindow != NULL
        && CFEqual(elementWindow, window);
    if (elementWindow != NULL) CFRelease(elementWindow);
    return belongs;
}

// The first action of `element` that a press could trigger (e.g. AXPress), or nil if pressing it does nothing.
static NSString* copyInteractiveAction(AXUIElementRef element) {
    CFArrayRef actions = NULL;
    if (AXUIElementCopyActionNames(element, &actions) != kAXErrorSuccess || actions == NULL) {
        return nil;
    }
    NSString *interactive = nil;
    for (CFIndex i = 0; i < CFArrayGetCount(actions); i++) {
        CFStringRef action = CFArrayGetValueAtIndex(actions, i);
        if (EMRActionIsInteractive(action)) {
            interactive = [(__bridge NSString *)action copy];
            break;
        }
    }
    CFRelease(actions);
    return interactive;
}

// Find a point in the window's title bar where a plain press starts a window drag. Modern windows often extend
// their content (sidebars, scroll areas) under a transparent title bar, so Accessibility rarely reports the title
// bar itself there; instead, accept any element of this window that isn't something a press would act on (a
// control, tab, text field, list row, proxy icon, splitter, web content...). `isTitleText` reports whether the
// point is on the title text, where ⌘-click has a meaning of its own (e.g. Finder's path menu).
static bool findTitleBarGrabPoint(AXUIElementRef window, CGPoint clickPoint, CGPoint *grabPoint, bool *isTitleText) {
    CFTypeRef positionValue = NULL;
    CFTypeRef sizeValue = NULL;
    CGPoint position;
    CGSize size;
    bool haveFrame = AXUIElementCopyAttributeValue(window, (__bridge CFStringRef)NSAccessibilityPositionAttribute, &positionValue) == kAXErrorSuccess
        && AXValueGetValue(positionValue, kAXValueCGPointType, &position)
        && AXUIElementCopyAttributeValue(window, (__bridge CFStringRef)NSAccessibilitySizeAttribute, &sizeValue) == kAXErrorSuccess
        && AXValueGetValue(sizeValue, kAXValueCGSizeType, &size);
    if (positionValue != NULL) CFRelease(positionValue);
    if (sizeValue != NULL) CFRelease(sizeValue);
    if (!haveFrame) {
        os_log(OS_LOG_DEFAULT, "EMR native drag: could not read window frame, falling back to Accessibility move");
        return false;
    }

    CGFloat candidateXs[EMR_TITLE_BAR_MAX_CANDIDATES];
    int candidateCount = EMRTitleBarCandidateXs(CGRectMake(position.x, position.y, size.width, size.height),
                                                clickPoint.x, EMR_TITLE_BAR_SIDE_INSET, candidateXs);
    CGFloat y = position.y + EMR_TITLE_BAR_PROBE_Y;

    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    bool found = false;
    for (int i = 0; i < candidateCount && !found; i++) {
        CGPoint candidate = CGPointMake(candidateXs[i], y);
        if (!pointIsOnDisplay(candidate)) {
            os_log(OS_LOG_DEFAULT, "EMR native drag: probe (%.0f, %.0f) is off screen", candidate.x, candidate.y);
            continue;
        }

        AXUIElementRef hit = NULL;
        AXError error = AXUIElementCopyElementAtPosition(systemWide, (float) candidate.x, (float) candidate.y, &hit);
        if (error != kAXErrorSuccess || hit == NULL) {
            os_log(OS_LOG_DEFAULT, "EMR native drag: probe (%.0f, %.0f) hit test failed (AXError %d)", candidate.x, candidate.y, (int) error);
            continue;
        }
        NSString *role = copyStringAttribute(hit, NSAccessibilityRoleAttribute);
        NSString *subrole = copyStringAttribute(hit, NSAccessibilitySubroleAttribute);
        bool sameWindow = elementBelongsToWindow(hit, window);
        bool blockingRole = role != nil && EMRRoleBlocksTitleBarDrag((__bridge CFStringRef)role);
        NSString *action = copyInteractiveAction(hit);
        if (sameWindow && !blockingRole && action == nil) {
            *grabPoint = candidate;
            *isTitleText = [role isEqualToString:NSAccessibilityStaticTextRole];
            found = true;
            os_log(OS_LOG_DEFAULT, "EMR native drag: probe (%.0f, %.0f) accepted: %{public}@ / %{public}@",
                   candidate.x, candidate.y, role, subrole);
        } else {
            os_log(OS_LOG_DEFAULT, "EMR native drag: probe (%.0f, %.0f) rejected: %{public}@ / %{public}@, sameWindow=%d, blockingRole=%d, action=%{public}@",
                   candidate.x, candidate.y, role, subrole, sameWindow, blockingRole, action);
        }
        CFRelease(hit);
    }
    CFRelease(systemWide);

    if (!found) {
        os_log(OS_LOG_DEFAULT, "EMR native drag: no draggable title bar point found, falling back to Accessibility move");
    }
    return found;
}

// We reported the snap key to the system as ⌥; report ⌥ released again so it doesn't stay stuck after the drop.
static void releaseRemappedSnapKey(EMRMoveResize *moveResize, CGEventFlags currentFlags) {
    if (![moveResize snapRemapDown]) return;
    [moveResize setSnapRemapDown:NO];
    if (currentFlags & kCGEventFlagMaskAlternate) return; // the real ⌥ is held as well

    // Posted after the current (release) event has gone through, and marked so our own tap ignores it
    dispatch_async(dispatch_get_main_queue(), ^{
        CGEventRef optionUp = CGEventCreateKeyboardEvent(NULL, (CGKeyCode) EMR_KEYCODE_OPTION, false);
        if (optionUp == NULL) return;
        CGEventSetType(optionUp, kCGEventFlagsChanged);
        CGEventSetFlags(optionUp, currentFlags);
        CGEventSetIntegerValueField(optionUp, kCGEventSourceUserData, EMR_SYNTHETIC_EVENT_MARKER);
        CGEventPost(kCGHIDEventTap, optionUp);
        CFRelease(optionUp);
    });
}

static void endSession(EMRMoveResize *moveResize, CGEventFlags currentFlags) {
    releaseRemappedSnapKey(moveResize, currentFlags);
    [moveResize setTracking:0];
    [moveResize setDragMode:EMRDragModeNone];
    [moveResize setWindow:nil];
    [moveResize setSnapZone:EMRSnapZoneNone];
    [moveResize setSnapFrame:CGRectNull];
}

// The snap zone the pointer selects on the display it is on, and the window frame for that zone.
static EMRSnapZone snapZoneAtPointer(CGPoint pointer, bool snapKeyHeld, CGRect *frame) {
    *frame = CGRectNull;
    CGDirectDisplayID display;
    uint32_t displayCount = 0;
    if (CGGetDisplaysWithPoint(pointer, 1, &display, &displayCount) != kCGErrorSuccess || displayCount == 0) {
        return EMRSnapZoneNone;
    }
    NSScreen *screen = nil;
    for (NSScreen *candidate in [NSScreen screens]) {
        if ([[[candidate deviceDescription] objectForKey:@"NSScreenNumber"] unsignedIntValue] == display) {
            screen = candidate;
            break;
        }
    }
    if (screen == nil) {
        return EMRSnapZoneNone;
    }
    CGRect bounds = CGDisplayBounds(display);
    CGFloat primaryHeight = NSHeight([[[NSScreen screens] firstObject] frame]);
    CGRect visible = EMRFlipRect(NSRectToCGRect([screen visibleFrame]), primaryHeight);
    CGFloat menuBarHeight = MAX(0, CGRectGetMinY(visible) - CGRectGetMinY(bounds));

    // Edges with another display beyond them don't stop the pointer, so they can't be pushed against
    unsigned outerEdges = 0;
    if (!pointIsOnDisplay(CGPointMake(CGRectGetMinX(bounds) - 1, pointer.y))) outerEdges |= EMREdgeLeft;
    if (!pointIsOnDisplay(CGPointMake(CGRectGetMaxX(bounds), pointer.y))) outerEdges |= EMREdgeRight;
    if (!pointIsOnDisplay(CGPointMake(pointer.x, CGRectGetMinY(bounds) - 1))) outerEdges |= EMREdgeTop;
    if (!pointIsOnDisplay(CGPointMake(pointer.x, CGRectGetMaxY(bounds)))) outerEdges |= EMREdgeBottom;

    EMRSnapZone zone = EMRSnapZoneForPointer(pointer, bounds, menuBarHeight, outerEdges, snapKeyHeld);
    *frame = EMRSnapZoneFrame(zone, visible);
    return zone;
}

static void setWindowFrame(AXUIElementRef window, CGRect frame) {
    AXValueRef position = AXValueCreate(kAXValueCGPointType, &frame.origin);
    AXValueRef size = AXValueCreate(kAXValueCGSizeType, &frame.size);
    // Size before and after moving: apps constrain the size to the display the window is on, which may change
    AXUIElementSetAttributeValue(window, (__bridge CFStringRef)NSAccessibilitySizeAttribute, size);
    AXUIElementSetAttributeValue(window, (__bridge CFStringRef)NSAccessibilityPositionAttribute, position);
    AXUIElementSetAttributeValue(window, (__bridge CFStringRef)NSAccessibilitySizeAttribute, size);
    CFRelease(position);
    CFRelease(size);
}

// Follow the pointer with the snap preview: show the zone it selects, or hide the preview when there is none.
static void updateSnapZone(EMRAppDelegate *delegate, EMRMoveResize *moveResize, CGPoint pointer, bool snapKeyHeld) {
    CGRect frame;
    EMRSnapZone zone = snapZoneAtPointer(pointer, snapKeyHeld, &frame);
    if (zone == (EMRSnapZone) [moveResize snapZone] && CGRectEqualToRect(frame, [moveResize snapFrame])) {
        return;
    }
    [moveResize setSnapZone:zone];
    [moveResize setSnapFrame:frame];
    if (zone == EMRSnapZoneNone) {
        [[delegate snapOverlay] hide];
    } else {
        [[delegate snapOverlay] showFrame:frame];
    }
}

// Advance the tracked pointer by the event's movement, without letting it leave the displays, and return how far
// it actually moved. At a screen edge the mouse keeps reporting movement although the pointer can't follow;
// applying that raw movement would keep pushing the window off screen.
static CGPoint advanceVirtualCursor(EMRMoveResize *moveResize, CGEventRef event) {
    CGPoint cursor = [moveResize virtualCursor];
    CGPoint wanted = CGPointMake(cursor.x + CGEventGetDoubleValueField(event, kCGMouseEventDeltaX),
                                 cursor.y + CGEventGetDoubleValueField(event, kCGMouseEventDeltaY));
    CGPoint moved = moveWithinDisplays(cursor, wanted);
    [moveResize setVirtualCursor:moved];
    return CGPointMake(moved.x - cursor.x, moved.y - cursor.y);
}

// Point the native-drag event at the title bar grab point that corresponds to where the pointer is now.
static void rewriteNativeDragEvent(EMRMoveResize *moveResize, CGEventRef event, CGEventFlags flags, CGEventFlags trigger, CGEventFlags snapMask) {
    CGPoint cursor = [moveResize virtualCursor];
    CGPoint offset = [moveResize grabOffset];
    CGPoint location = CGPointMake(cursor.x + offset.x, cursor.y + offset.y);
    if (!pointIsOnDisplay(location)) {
        // e.g. a grab point above the pointer while the pointer is at the top of the screen: pin it to that display
        CGDirectDisplayID display;
        uint32_t displayCount = 0;
        if (CGGetDisplaysWithPoint(cursor, 1, &display, &displayCount) == kCGErrorSuccess && displayCount > 0) {
            CGRect bounds = CGDisplayBounds(display);
            location.x = MAX(CGRectGetMinX(bounds), MIN(location.x, CGRectGetMaxX(bounds) - 1));
            location.y = MAX(CGRectGetMinY(bounds), MIN(location.y, CGRectGetMaxY(bounds) - 1));
        }
    }
    CGEventSetLocation(event, location);
    CGEventSetFlags(event, EMRNativeDragFlags(flags, trigger, snapMask));
}

CGEventRef myCGEventCallback(CGEventTapProxy __unused proxy, CGEventType type, CGEventRef event, void *refcon) {

    EMRAppDelegate *ourDelegate = (__bridge EMRAppDelegate*)refcon;
    EMRMoveResize* moveResize = [EMRMoveResize instance];

    if ((type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput)) {
        // need to re-enable our eventTap (We got disabled.  Usually happens on a slow resizing app)
        CGEventTapEnable([moveResize eventTap], true);
        return event;
    }

    if (![ourDelegate sessionActive]) {
        return event;
    }

    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == EMR_SYNTHETIC_EVENT_MARKER) {
        return event;
    }

    int keyModifierFlags = [ourDelegate modifierFlags];
    bool shouldMiddleClickResize = [ourDelegate shouldMiddleClickResize];
    bool resizeOnly = [ourDelegate resizeOnly];
    CGEventType resizeModifierDown = kCGEventRightMouseDown;
    CGEventType resizeModifierDragged = kCGEventRightMouseDragged;
    CGEventType resizeModifierUp = kCGEventRightMouseUp;
    bool handled = NO;

    if (shouldMiddleClickResize){
        resizeModifierDown = kCGEventOtherMouseDown;
        resizeModifierDragged = kCGEventOtherMouseDragged;
        resizeModifierUp = kCGEventOtherMouseUp;
    }

    CGEventFlags flags = CGEventGetFlags(event);
    bool snapZones = [ourDelegate snapZones];
    // The snap key selects zones without reaching the screen edges (snap zones), or stands in for macOS's ⌥ tiling
    // key (native drags); it can't also be part of the trigger combo
    CGEventFlags snapMask = ([ourDelegate nativeDrag] || snapZones) ? ([ourDelegate snapKeyFlags] & ~keyModifierFlags) : 0;
    enum EMRDragMode dragMode = [moveResize dragMode];

    if (type == kCGEventFlagsChanged) {
        if (dragMode == EMRDragModeAXMove && snapZones) {
            // the snap key may go down or up without the mouse moving
            updateSnapZone(ourDelegate, moveResize, CGEventGetLocation(event), (flags & snapMask) != 0);
        }
        if (dragMode == EMRDragModeNativeMove && snapMask != 0) {
            if (snapMask != kCGEventFlagMaskAlternate
                    && EMRKeycodeIsModifier(CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode), snapMask)) {
                // Report the snap key going down/up as ⌥ going down/up
                CGEventSetIntegerValueField(event, kCGKeyboardEventKeycode, EMR_KEYCODE_OPTION);
                [moveResize setSnapRemapDown:(flags & snapMask) != 0];
                os_log(OS_LOG_DEFAULT, "EMR native drag: snap key %{public}s, reported as option", [moveResize snapRemapDown] ? "down" : "up");
            }
            CGEventSetFlags(event, EMRRemapSnapKey(flags, snapMask));
        }
        return event;
    }

    bool sessionOpen = [moveResize tracking] > 0;
    if (sessionOpen && (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown)) {
        CGEventType sessionDown = dragMode == EMRDragModeResize ? resizeModifierDown : kCGEventLeftMouseDown;
        if (type != sessionDown) {
            // another button pressed in the middle of our drag; not for us
            return event;
        }
        // A new press of the session's button means we missed its release (e.g. while the tap was disabled)
        [[ourDelegate snapOverlay] hide];
        endSession(moveResize, flags);
        sessionOpen = false;
        dragMode = EMRDragModeNone;
    }

    // Modifiers are only checked when a session starts. Once started, the session follows the drag through to the
    // release, whatever modifiers are pressed or released meanwhile (e.g. ⌥ for macOS tiling).
    if (!sessionOpen) {
        if (keyModifierFlags == 0) {
            // No modifier keys set. Disable behaviour.
            return event;
        }
        // Require our modifiers and no extra ones (i.e. holding down Cmd+Ctrl+Alt should not invoke our action), except
        // the snap key on a move press, as it may already be held when a native drag starts.
        CGEventFlags allowedExtra = type == kCGEventLeftMouseDown ? snapMask : 0;
        if (!EMRModifiersMatch(flags, keyModifierFlags, allowedExtra)) {
            return event;
        }
    }

    if (!sessionOpen && ((type == kCGEventLeftMouseDown && !resizeOnly)
            || type == resizeModifierDown)) {
        CGPoint mouseLocation = CGEventGetLocation(event);
        [moveResize setTracking:CACurrentMediaTime()];

        AXUIElementRef _systemWideElement;
        AXUIElementRef _clickedWindow = NULL;
        _systemWideElement = AXUIElementCreateSystemWide();

        AXUIElementRef _element;
        if ((AXUIElementCopyElementAtPosition(_systemWideElement, (float) mouseLocation.x, (float) mouseLocation.y, &_element) == kAXErrorSuccess) && _element) {
            CFTypeRef _role;
            if (AXUIElementCopyAttributeValue(_element, (__bridge CFStringRef)NSAccessibilityRoleAttribute, &_role) == kAXErrorSuccess) {
                if ([(__bridge NSString *)_role isEqualToString:NSAccessibilityWindowRole]) {
                    _clickedWindow = _element;
                }
                if (_role != NULL) CFRelease(_role);
            }
            CFTypeRef _window;
            if (AXUIElementCopyAttributeValue(_element, (__bridge CFStringRef)NSAccessibilityWindowAttribute, &_window) == kAXErrorSuccess) {
                if (_element != NULL) CFRelease(_element);
                _clickedWindow = (AXUIElementRef)_window;
            }
        }
        CFRelease(_systemWideElement);
        
        pid_t PID;
        NSRunningApplication* app;
        if(!AXUIElementGetPid(_clickedWindow, &PID)) {
            app = [NSRunningApplication runningApplicationWithProcessIdentifier:PID];
            if ([[ourDelegate getDisabledApps] objectForKey:[app bundleIdentifier]] != nil) {
                [moveResize setTracking:0];
                return event;
            }
            [ourDelegate setMostRecentApp:app];
        }

        if([ourDelegate shouldBringWindowToFront]){
            if (app != nil) {
                [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
            }
            AXUIElementPerformAction(_clickedWindow, kAXRaiseAction);
        }
        
        CFTypeRef _cPosition = nil;
        NSPoint cTopLeft;
        if (AXUIElementCopyAttributeValue((AXUIElementRef)_clickedWindow, (__bridge CFStringRef)NSAccessibilityPositionAttribute, &_cPosition) == kAXErrorSuccess) {
            if (!AXValueGetValue(_cPosition, kAXValueCGPointType, (void *)&cTopLeft)) {
                NSLog(@"ERROR: Could not decode position");
                cTopLeft = NSMakePoint(0, 0);
            }
            CFRelease(_cPosition);
        }
        
        cTopLeft.x = (int) cTopLeft.x;
        cTopLeft.y = (int) cTopLeft.y;

        [moveResize setWndPosition:cTopLeft];
        [moveResize setWindow:_clickedWindow];

        CGPoint grabPoint;
        bool grabOnTitleText = false;
        [moveResize setVirtualCursor:mouseLocation];
        if (type == resizeModifierDown) {
            [moveResize setDragMode:EMRDragModeResize];
        } else if ([ourDelegate nativeDrag] && !snapZones && _clickedWindow != NULL
                   && findTitleBarGrabPoint(_clickedWindow, mouseLocation, &grabPoint, &grabOnTitleText)) {
            // Turn the press into a press on the window's title bar and let it through: the window server then
            // performs a real window drag, which is what macOS tiling (and other window managers) react to.
            [moveResize setDragMode:EMRDragModeNativeMove];
            [moveResize setGrabOffset:CGPointMake(grabPoint.x - mouseLocation.x, grabPoint.y - mouseLocation.y)];
            CGEventSetLocation(event, grabPoint);
            // Keep ⌘ on the press unless bringing the window to front: a ⌘-title-bar drag moves a window without
            // activating it. Not on the title text though, where ⌘-click opens e.g. Finder's path menu.
            CGEventFlags keptTrigger = ([ourDelegate shouldBringWindowToFront] || grabOnTitleText)
                ? 0 : (keyModifierFlags & kCGEventFlagMaskCommand);
            CGEventSetFlags(event, EMRNativeDragFlags(flags, keyModifierFlags & ~keptTrigger, snapMask));
            os_log(OS_LOG_DEFAULT, "EMR native drag: started, title bar grab point (%.0f, %.0f), offset (%.0f, %.0f)",
                   grabPoint.x, grabPoint.y, grabPoint.x - mouseLocation.x, grabPoint.y - mouseLocation.y);
        } else {
            [moveResize setDragMode:EMRDragModeAXMove];
        }

        if (_clickedWindow != nil) CFRelease(_clickedWindow);
        if ([moveResize dragMode] == EMRDragModeNativeMove) {
            return event;
        }
        handled = YES;
    }

    if (type == kCGEventLeftMouseDragged
            && [moveResize dragMode] == EMRDragModeNativeMove) {
        advanceVirtualCursor(moveResize, event);
        rewriteNativeDragEvent(moveResize, event, flags, keyModifierFlags, snapMask);
        return event;
    }

    if (type == kCGEventLeftMouseUp
            && [moveResize dragMode] == EMRDragModeNativeMove) {
        rewriteNativeDragEvent(moveResize, event, flags, keyModifierFlags, snapMask);
        endSession(moveResize, flags);
        return event;
    }

    if (type == kCGEventLeftMouseDragged
            && [moveResize dragMode] == EMRDragModeAXMove) {
        AXUIElementRef _clickedWindow = [moveResize window];
        CGPoint delta = advanceVirtualCursor(moveResize, event);
        double deltaX = delta.x;
        double deltaY = delta.y;

        NSPoint cTopLeft = [moveResize wndPosition];
        NSPoint thePoint;
        thePoint.x = cTopLeft.x + deltaX;
        thePoint.y = cTopLeft.y + deltaY;
        [moveResize setWndPosition:thePoint];
        CFTypeRef _position;

        // actually applying the change is expensive, so only do it every kMoveFilterInterval seconds
        if (CACurrentMediaTime() - [moveResize tracking] > ourDelegate.moveFilterInterval) {
            _position = (CFTypeRef) (AXValueCreate(kAXValueCGPointType, (const void *) &thePoint));
            AXUIElementSetAttributeValue(_clickedWindow, (__bridge CFStringRef) NSAccessibilityPositionAttribute, (CFTypeRef *) _position);
            if (_position != NULL) CFRelease(_position);
            [moveResize setTracking:CACurrentMediaTime()];
        }
        if (snapZones) {
            updateSnapZone(ourDelegate, moveResize, CGEventGetLocation(event), (flags & snapMask) != 0);
        }
        handled = YES;
    }

    if (type == resizeModifierDown) {
        AXUIElementRef _clickedWindow = [moveResize window];

        // on resizeModifierDown click, record which direction we should resize in on the drag
        struct ResizeSection resizeSection;

        CGPoint clickPoint = CGEventGetLocation(event);

        NSPoint cTopLeft = [moveResize wndPosition];

        clickPoint.x -= cTopLeft.x;
        clickPoint.y -= cTopLeft.y;

        CFTypeRef _cSize;
        NSSize cSize;
        if (!(AXUIElementCopyAttributeValue((AXUIElementRef)_clickedWindow, (__bridge CFStringRef)NSAccessibilitySizeAttribute, &_cSize) == kAXErrorSuccess)
                || !AXValueGetValue(_cSize, kAXValueCGSizeType, (void *)&cSize)) {
            NSLog(@"ERROR: Could not decode size");
            return NULL;
        }
        CFRelease(_cSize);

        NSSize wndSize = cSize;

        if (clickPoint.x < wndSize.width/3) {
            resizeSection.xResizeDirection = left;
        } else if (clickPoint.x > 2*wndSize.width/3) {
            resizeSection.xResizeDirection = right;
        } else {
            resizeSection.xResizeDirection = noX;
        }

        if (clickPoint.y < wndSize.height/3) {
            resizeSection.yResizeDirection = bottom;
        } else  if (clickPoint.y > 2*wndSize.height/3) {
            resizeSection.yResizeDirection = top;
        } else {
            resizeSection.yResizeDirection = noY;
        }

        [moveResize setWndSize:wndSize];
        [moveResize setResizeSection:resizeSection];
        handled = YES;
    }

    if (type == resizeModifierDragged
            && [moveResize dragMode] == EMRDragModeResize) {
        AXUIElementRef _clickedWindow = [moveResize window];
        struct ResizeSection resizeSection = [moveResize resizeSection];
        CGPoint delta = advanceVirtualCursor(moveResize, event);
        int deltaX = (int) delta.x;
        int deltaY = (int) delta.y;

        NSPoint cTopLeft = [moveResize wndPosition];
        NSSize wndSize = [moveResize wndSize];

        switch (resizeSection.xResizeDirection) {
            case right:
                wndSize.width += deltaX;
                break;
            case left:
                wndSize.width -= deltaX;
                cTopLeft.x += deltaX;
                break;
            case noX:
                // nothing to do
                break;
            default:
                [NSException raise:@"Unknown xResizeSection" format:@"No case for %d", resizeSection.xResizeDirection];
        }

        switch (resizeSection.yResizeDirection) {
            case top:
                wndSize.height += deltaY;
                break;
            case bottom:
                wndSize.height -= deltaY;
                cTopLeft.y += deltaY;
                break;
            case noY:
                // nothing to do
                break;
            default:
                [NSException raise:@"Unknown yResizeSection" format:@"No case for %d", resizeSection.yResizeDirection];
        }

        [moveResize setWndPosition:cTopLeft];
        [moveResize setWndSize:wndSize];

        // actually applying the change is expensive, so only do it every kResizeFilterInterval events
        if (CACurrentMediaTime() - [moveResize tracking] > ourDelegate.resizeFilterInterval) {
            // only make a call to update the position if we need to
            if (resizeSection.xResizeDirection == left || resizeSection.yResizeDirection == bottom) {
                CFTypeRef _position = (CFTypeRef)(AXValueCreate(kAXValueCGPointType, (const void *)&cTopLeft));
                AXUIElementSetAttributeValue(_clickedWindow, (__bridge CFStringRef)NSAccessibilityPositionAttribute, (CFTypeRef *)_position);
                CFRelease(_position);
            }

            CFTypeRef _size = (CFTypeRef)(AXValueCreate(kAXValueCGSizeType, (const void *)&wndSize));
            AXUIElementSetAttributeValue((AXUIElementRef)_clickedWindow, (__bridge CFStringRef)NSAccessibilitySizeAttribute, (CFTypeRef *)_size);
            CFRelease(_size);
            [moveResize setTracking:CACurrentMediaTime()];
        }
        handled = YES;
    }

    if (type == kCGEventLeftMouseUp && [moveResize dragMode] == EMRDragModeAXMove) {
        AXUIElementRef window = [moveResize window];
        if (window != NULL) {
            if ([moveResize snapZone] != EMRSnapZoneNone) {
                setWindowFrame(window, [moveResize snapFrame]);
            } else {
                // moves are applied at most once per refresh interval, so the last one may not have been applied yet
                NSPoint position = [moveResize wndPosition];
                AXValueRef value = AXValueCreate(kAXValueCGPointType, &position);
                AXUIElementSetAttributeValue(window, (__bridge CFStringRef)NSAccessibilityPositionAttribute, value);
                CFRelease(value);
            }
        }
        [[ourDelegate snapOverlay] hide];
        endSession(moveResize, flags);
        handled = YES;
    }

    if (type == resizeModifierUp && [moveResize dragMode] == EMRDragModeResize) {
        endSession(moveResize, flags);
        handled = YES;
    }
    
    if (handled) {
        return NULL;
    }
    else {
        return event;
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification
{
    const void * keys[] = { kAXTrustedCheckOptionPrompt };
    const void * values[] = { kCFBooleanTrue };

    CFDictionaryRef options = CFDictionaryCreate(
            kCFAllocatorDefault,
            keys,
            values,
            sizeof(keys) / sizeof(*keys),
            &kCFCopyStringDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);

    if (!AXIsProcessTrustedWithOptions(options)) {
        // don't have permission to do our thing right now... AXIsProcessTrustedWithOptions prompted the user to fix
        // this, so hopefully on next launch we'll be good to go
        NSLog(@"Missing permissions");
        exit(1);
    }
    
    [self initMenuItems];

    // Retrieve the Key press modifier flags to activate move/resize actions.
    keyModifierFlags = [preferences modifierFlags];
    
    CFRunLoopSourceRef runLoopSource;

    CGEventMask eventMask = CGEventMaskBit( kCGEventLeftMouseDown )
                    | CGEventMaskBit( kCGEventRightMouseDown )
                    | CGEventMaskBit( kCGEventOtherMouseDown )
                    | CGEventMaskBit( kCGEventLeftMouseDragged )
                    | CGEventMaskBit( kCGEventRightMouseDragged )
                    | CGEventMaskBit( kCGEventOtherMouseDragged )
                    | CGEventMaskBit( kCGEventLeftMouseUp )
                    | CGEventMaskBit( kCGEventRightMouseUp )
                    | CGEventMaskBit( kCGEventOtherMouseUp )
                    | CGEventMaskBit( kCGEventFlagsChanged )
    ;

    CFMachPortRef eventTap = CGEventTapCreate(kCGHIDEventTap,
                                              kCGHeadInsertEventTap,
                                              kCGEventTapOptionDefault,
                                              eventMask,
                                              myCGEventCallback,
                                              (__bridge void * _Nullable)self);

    if (!eventTap) {
        NSLog(@"Couldn't create event tap!");
        exit(1);
    }

    runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0);


    EMRMoveResize *moveResize = [EMRMoveResize instance];
    [moveResize setEventTap:eventTap];
    [moveResize setRunLoopSource:runLoopSource];
    [self enableRunLoopSource:moveResize];
    CFRelease(runLoopSource);

    _sessionActive = true;
    [[[NSWorkspace sharedWorkspace] notificationCenter]
            addObserver:self
            selector:@selector(becameActive:)
            name:NSWorkspaceSessionDidBecomeActiveNotification
            object:nil];

    [[[NSWorkspace sharedWorkspace] notificationCenter]
            addObserver:self
            selector:@selector(becameInactive:)
            name:NSWorkspaceSessionDidResignActiveNotification
            object:nil];
    
    [self reconstructDisabledAppsSubmenu];
}

- (void)becameActive:(NSNotification*) notification {
    _sessionActive = true;
}

- (void)becameInactive:(NSNotification*) notification {
    _sessionActive = false;
}

-(void)awakeFromNib{
    NSImage *icon = [NSImage imageNamed:@"MenuIcon"];
    statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    [statusItem setMenu:statusMenu];
    [statusItem setImage:icon];
    [statusMenu setAutoenablesItems:NO];
    [[statusMenu itemAtIndex:0] setEnabled:NO];
}

- (void)enableRunLoopSource:(EMRMoveResize*)moveResize {
    CFRunLoopAddSource(CFRunLoopGetCurrent(), [moveResize runLoopSource], kCFRunLoopCommonModes);
    CGEventTapEnable([moveResize eventTap], true);
}

- (void)disableRunLoopSource:(EMRMoveResize*)moveResize {
    CGEventTapEnable([moveResize eventTap], false);
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), [moveResize runLoopSource], kCFRunLoopCommonModes);
}

- (void)initMenuItems {
    [_altMenu setState:0];
    [_cmdMenu setState:0];
    [_ctrlMenu setState:0];
    [_shiftMenu setState:0];
    [_fnMenu setState:0];
    [_disabledMenu setState:0];
    [_bringWindowFrontMenu setState:0];
    [_middleClickResizeMenu setState:0];

    bool shouldBringWindowToFront = [preferences shouldBringWindowToFront];
    bool shouldMiddleClickResize = [preferences shouldMiddleClickResize];
    bool resizeOnly = [preferences resizeOnly];

    if(shouldBringWindowToFront){
        [_bringWindowFrontMenu setState:1];
    }
    if(shouldMiddleClickResize){
        [_middleClickResizeMenu setState:1];
    }
    if(resizeOnly){
        [_resizeOnlyMenu setState:1];
    }
    [_nativeDragMenu setState:[preferences nativeDrag]];
    [_snapZonesMenu setState:[preferences snapZones]];
    [self updateSnapKeyMenu];
    
    NSSet* flags = [preferences getFlagStringSet];
    if ([flags containsObject:ALT_KEY]) {
        [_altMenu setState:1];
    }
    if ([flags containsObject:CMD_KEY]) {
        [_cmdMenu setState:1];
    }
    if ([flags containsObject:CTRL_KEY]) {
        [_ctrlMenu setState:1];
    }
    if ([flags containsObject:SHIFT_KEY]) {
        [_shiftMenu setState:1];
    }
    if ([flags containsObject:FN_KEY]) {
        [_fnMenu setState:1];
    }
}

- (IBAction)modifierToggle:(id)sender {
    NSMenuItem *menu = (NSMenuItem*)sender;
    BOOL newState = ![menu state];
    [menu setState:newState];
    [preferences setModifierKey:[menu title] enabled:newState];
    keyModifierFlags = [preferences modifierFlags];
    [self updateSnapKeyMenu];
}

// Tick the configured snap key; keys that are part of the trigger combo can't be the snap key.
- (void)updateSnapKeyMenu {
    NSString *snapKey = [preferences snapKey];
    NSSet *triggerKeys = [preferences getFlagStringSet];
    BOOL enabled = ![_disabledMenu state] && ([preferences nativeDrag] || [preferences snapZones]);
    [_snapKeyMenu setEnabled:enabled];
    for (NSMenuItem *item in [[_snapKeyMenu submenu] itemArray]) {
        NSString *key = [[item title] uppercaseString];
        [item setState:[key isEqualToString:snapKey]];
        [item setEnabled:enabled && ![triggerKeys containsObject:key]];
    }
}

- (IBAction)toggleNativeDrag:(id)sender {
    NSMenuItem *menu = (NSMenuItem*)sender;
    BOOL newState = ![menu state];
    [menu setState:newState];
    [preferences setNativeDrag:newState];
    if (newState) {
        // macOS tiling and our snap zones would both act on the same drop
        [preferences setSnapZones:NO];
        [_snapZonesMenu setState:NO];
    }
    [self updateSnapKeyMenu];
}

- (IBAction)toggleSnapZones:(id)sender {
    NSMenuItem *menu = (NSMenuItem*)sender;
    BOOL newState = ![menu state];
    [menu setState:newState];
    [preferences setSnapZones:newState];
    if (newState) {
        [preferences setNativeDrag:NO];
        [_nativeDragMenu setState:NO];
    }
    [self updateSnapKeyMenu];
}

- (EMRSnapOverlay*)snapOverlay {
    if (snapOverlay == nil) {
        snapOverlay = [[EMRSnapOverlay alloc] init];
    }
    return snapOverlay;
}

- (IBAction)selectSnapKey:(id)sender {
    [preferences setSnapKey:[(NSMenuItem*)sender title]];
    [self updateSnapKeyMenu];
}

- (IBAction)resetToDefaults:(id)sender {
    EMRMoveResize* moveResize = [EMRMoveResize instance];
    [preferences setToDefaults];
    [self initMenuItems];
    [self setMenusEnabled:YES];
    [self enableRunLoopSource:moveResize];
    keyModifierFlags = [preferences modifierFlags];
}

- (IBAction)toggleBringWindowToFront:(id)sender {
    NSMenuItem *menu = (NSMenuItem*)sender;
    BOOL newState = ![menu state];
    [menu setState:newState];
    [preferences setShouldBringWindowToFront:newState];
}

- (IBAction)toggleMiddleClickResize:(id)sender {
    NSMenuItem *menu = (NSMenuItem*)sender;
    BOOL newState = ![menu state];
    [menu setState:newState];
    [preferences setShouldMiddleClickResize:newState];
}

- (IBAction)toggleDisabled:(id)sender {
    EMRMoveResize* moveResize = [EMRMoveResize instance];
    if ([_disabledMenu state] == 0) {
        // We are enabled, disable
        [_disabledMenu setState:YES];
        [self setMenusEnabled:NO];
        [self disableRunLoopSource:moveResize];
    }
    else {
        // We are disabled, enable
        [_disabledMenu setState:NO];
        [self setMenusEnabled:YES];
        [self enableRunLoopSource:moveResize];
    }
}

- (IBAction)toggleResizeOnly:(id)sender {
    NSMenuItem *menu = (NSMenuItem*)sender;
    BOOL newState = ![menu state];
    [menu setState:newState];
    [preferences setResizeOnly:newState];
}

- (IBAction)disableLastApp:(id)sender {
    [preferences setDisabledForApp:[lastApp bundleIdentifier] withLocalizedName:[lastApp localizedName] disabled:YES];
    [_lastAppMenu setEnabled:FALSE];
    [self reconstructDisabledAppsSubmenu];
}

- (IBAction)enableDisabledApp:(id)sender {
    NSString *bundleId = [sender representedObject];
    [preferences setDisabledForApp:bundleId withLocalizedName:nil disabled:NO];
    if (lastApp != nil && [[lastApp bundleIdentifier] isEqualToString:bundleId]) {
        [_lastAppMenu setEnabled:YES];
    }
    [self reconstructDisabledAppsSubmenu];
}

- (int)modifierFlags {
    return keyModifierFlags;
}
- (void) setMostRecentApp:(NSRunningApplication*)app {
    lastApp = app;
    [_lastAppMenu setTitle:[NSString stringWithFormat:@"Disable for %@", [app localizedName]]];
    [_lastAppMenu setEnabled:YES];
}
- (NSDictionary*) getDisabledApps {
    return [preferences getDisabledApps];
}
-(BOOL)shouldBringWindowToFront {
    return [preferences shouldBringWindowToFront];
}
-(BOOL)shouldMiddleClickResize {
    return [preferences shouldMiddleClickResize];
}
-(BOOL)resizeOnly {
    return [preferences resizeOnly];
}
-(BOOL)nativeDrag {
    return [preferences nativeDrag];
}
-(BOOL)snapZones {
    return [preferences snapZones];
}
-(int)snapKeyFlags {
    return [preferences snapKeyFlags];
}

- (void)setMenusEnabled:(BOOL)enabled {
    [_altMenu setEnabled:enabled];
    [_cmdMenu setEnabled:enabled];
    [_ctrlMenu setEnabled:enabled];
    [_shiftMenu setEnabled:enabled];
    [_fnMenu setEnabled:enabled];
    [_bringWindowFrontMenu setEnabled:enabled];
    [_middleClickResizeMenu setEnabled:enabled];
    [_nativeDragMenu setEnabled:enabled];
    [_snapZonesMenu setEnabled:enabled];
    [self updateSnapKeyMenu];
}

- (void)reconstructDisabledAppsSubmenu {
    NSMenu *submenu = [[NSMenu alloc] init];
    NSDictionary *disabledApps = [self getDisabledApps];
    for (id bundleIdentifier in disabledApps) {
        NSMenuItem *item = [submenu addItemWithTitle:[disabledApps objectForKey:bundleIdentifier] action:@selector(enableDisabledApp:) keyEquivalent:@""];
        [item setRepresentedObject:bundleIdentifier];
    }
    [_disabledAppsMenu setSubmenu:submenu];
    [_disabledAppsMenu setEnabled:([disabledApps count] > 0)];
}

@end
