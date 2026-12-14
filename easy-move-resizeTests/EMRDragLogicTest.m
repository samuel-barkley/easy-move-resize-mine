#import <XCTest/XCTest.h>
#import "EMRDragLogic.h"

@interface EMRDragLogicTest : XCTestCase

@end

@implementation EMRDragLogicTest

- (void)testModifiersMatchRequiresAllTriggerKeys {
    CGEventFlags trigger = kCGEventFlagMaskCommand | kCGEventFlagMaskControl;
    XCTAssertTrue(EMRModifiersMatch(kCGEventFlagMaskCommand | kCGEventFlagMaskControl, trigger, 0));
    XCTAssertFalse(EMRModifiersMatch(kCGEventFlagMaskCommand, trigger, 0));
    XCTAssertFalse(EMRModifiersMatch(0, 0, 0), "No trigger configured means disabled");
}

- (void)testModifiersMatchRejectsExtraKeysUnlessAllowed {
    CGEventFlags trigger = kCGEventFlagMaskCommand;
    CGEventFlags withAlt = kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate;
    CGEventFlags withShift = kCGEventFlagMaskCommand | kCGEventFlagMaskShift;
    XCTAssertFalse(EMRModifiersMatch(withAlt, trigger, 0));
    XCTAssertTrue(EMRModifiersMatch(withShift, trigger, kCGEventFlagMaskShift), "The snap key may already be held");
    XCTAssertFalse(EMRModifiersMatch(withAlt, trigger, kCGEventFlagMaskShift));
}

- (void)testModifiersMatchIgnoresNonModifierBits {
    CGEventFlags flags = kCGEventFlagMaskCommand | kCGEventFlagMaskNonCoalesced | NX_DEVICELCMDKEYMASK;
    XCTAssertTrue(EMRModifiersMatch(flags, kCGEventFlagMaskCommand, 0));
}

- (void)testRemapSnapKeyReportsShiftAsOption {
    CGEventFlags flags = kCGEventFlagMaskCommand | NX_DEVICELCMDKEYMASK | kCGEventFlagMaskShift | NX_DEVICELSHIFTKEYMASK;
    CGEventFlags remapped = EMRRemapSnapKey(flags, kCGEventFlagMaskShift);
    XCTAssertEqual(remapped & kCGEventFlagMaskShift, 0);
    XCTAssertEqual(remapped & (NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK), 0);
    XCTAssertEqual(remapped & kCGEventFlagMaskAlternate, kCGEventFlagMaskAlternate);
    XCTAssertEqual(remapped & NX_DEVICELALTKEYMASK, NX_DEVICELALTKEYMASK);
    XCTAssertEqual(remapped & kCGEventFlagMaskCommand, kCGEventFlagMaskCommand, "Other modifiers are untouched");
}

- (void)testRemapSnapKeyIsNoOpWhenNotHeldOrOption {
    CGEventFlags flags = kCGEventFlagMaskCommand;
    XCTAssertEqual(EMRRemapSnapKey(flags, kCGEventFlagMaskShift), flags);
    XCTAssertEqual(EMRRemapSnapKey(flags | kCGEventFlagMaskAlternate, kCGEventFlagMaskAlternate), flags | kCGEventFlagMaskAlternate);
    XCTAssertEqual(EMRRemapSnapKey(flags | kCGEventFlagMaskShift, 0), flags | kCGEventFlagMaskShift);
}

- (void)testNativeDragFlagsStripTriggerAndMapSnapKey {
    CGEventFlags trigger = kCGEventFlagMaskCommand | kCGEventFlagMaskControl;
    CGEventFlags flags = trigger | NX_DEVICELCMDKEYMASK | NX_DEVICELCTLKEYMASK | kCGEventFlagMaskShift | NX_DEVICERSHIFTKEYMASK;
    CGEventFlags result = EMRNativeDragFlags(flags, trigger, kCGEventFlagMaskShift);
    XCTAssertEqual(result & EMR_ALL_MODIFIERS_MASK, kCGEventFlagMaskAlternate);
    XCTAssertEqual(result & (NX_DEVICELCMDKEYMASK | NX_DEVICELCTLKEYMASK | NX_DEVICERSHIFTKEYMASK), 0);
}

- (void)testNativeDragFlagsKeepRealOption {
    CGEventFlags trigger = kCGEventFlagMaskCommand;
    CGEventFlags flags = trigger | kCGEventFlagMaskAlternate;
    XCTAssertEqual(EMRNativeDragFlags(flags, trigger, kCGEventFlagMaskAlternate) & EMR_ALL_MODIFIERS_MASK, kCGEventFlagMaskAlternate);
    XCTAssertEqual(EMRNativeDragFlags(flags, trigger, kCGEventFlagMaskShift) & EMR_ALL_MODIFIERS_MASK, kCGEventFlagMaskAlternate);
}

- (void)testKeycodeIsModifier {
    XCTAssertTrue(EMRKeycodeIsModifier(EMR_KEYCODE_SHIFT, kCGEventFlagMaskShift));
    XCTAssertTrue(EMRKeycodeIsModifier(EMR_KEYCODE_RIGHT_SHIFT, kCGEventFlagMaskShift));
    XCTAssertTrue(EMRKeycodeIsModifier(EMR_KEYCODE_FUNCTION, kCGEventFlagMaskSecondaryFn));
    XCTAssertFalse(EMRKeycodeIsModifier(EMR_KEYCODE_SHIFT, kCGEventFlagMaskAlternate));
    XCTAssertFalse(EMRKeycodeIsModifier(0, kCGEventFlagMaskShift), "keycode 0 is 'A'");
    XCTAssertFalse(EMRKeycodeIsModifier(EMR_KEYCODE_SHIFT, 0));
}

- (void)testTitleBarCandidatesStartAtClickX {
    CGFloat xs[EMR_TITLE_BAR_MAX_CANDIDATES];
    int count = EMRTitleBarCandidateXs(CGRectMake(100, 50, 800, 600), 400, 90, xs);
    XCTAssertEqual(count, 6);
    XCTAssertEqual(xs[0], 400);
    XCTAssertEqual(xs[1], 500);  // middle
    XCTAssertEqual(xs[2], 190);  // left inset
    XCTAssertEqual(xs[3], 810);  // right inset
    XCTAssertEqual(xs[4], 300);  // quarter
    XCTAssertEqual(xs[5], 700);  // three quarters
}

- (void)testTitleBarCandidatesClampClickAndDropDuplicates {
    CGFloat xs[EMR_TITLE_BAR_MAX_CANDIDATES];
    int count = EMRTitleBarCandidateXs(CGRectMake(0, 0, 400, 300), 10, 90, xs);
    // click clamps to the left inset (90), which duplicates the left inset candidate; the quarter (100) is kept
    XCTAssertEqual(count, 5);
    XCTAssertEqual(xs[0], 90);
    XCTAssertEqual(xs[1], 200);
    XCTAssertEqual(xs[2], 310);
    XCTAssertEqual(xs[3], 100);
    XCTAssertEqual(xs[4], 300);
}

- (void)testTitleBarCandidatesForNarrowWindowUseMiddle {
    CGFloat xs[EMR_TITLE_BAR_MAX_CANDIDATES];
    int count = EMRTitleBarCandidateXs(CGRectMake(20, 0, 150, 300), 30, 90, xs);
    XCTAssertEqual(count, 1);
    XCTAssertEqual(xs[0], 95);
}

- (void)testRolesThatBlockTitleBarDrag {
    XCTAssertTrue(EMRRoleBlocksTitleBarDrag(CFSTR("AXButton")));
    XCTAssertTrue(EMRRoleBlocksTitleBarDrag(CFSTR("AXTabGroup")));
    XCTAssertTrue(EMRRoleBlocksTitleBarDrag(CFSTR("AXImage")), "e.g. a document proxy icon");
    XCTAssertTrue(EMRRoleBlocksTitleBarDrag(CFSTR("AXRow")));
    XCTAssertTrue(EMRRoleBlocksTitleBarDrag(CFSTR("AXSplitter")));
    XCTAssertFalse(EMRRoleBlocksTitleBarDrag(CFSTR("AXWindow")));
    XCTAssertFalse(EMRRoleBlocksTitleBarDrag(CFSTR("AXToolbar")));
    XCTAssertFalse(EMRRoleBlocksTitleBarDrag(CFSTR("AXGroup")));
    XCTAssertFalse(EMRRoleBlocksTitleBarDrag(CFSTR("AXScrollArea")), "content extending under a transparent title bar");
    XCTAssertFalse(EMRRoleBlocksTitleBarDrag(CFSTR("AXStaticText")));
}

- (void)testInteractiveActions {
    XCTAssertTrue(EMRActionIsInteractive(CFSTR("AXPress")));
    XCTAssertTrue(EMRActionIsInteractive(CFSTR("AXConfirm")));
    XCTAssertFalse(EMRActionIsInteractive(CFSTR("AXRaise")));
    XCTAssertFalse(EMRActionIsInteractive(CFSTR("AXShowMenu")));
    XCTAssertFalse(EMRActionIsInteractive(CFSTR("AXScrollToVisible")));
}

// A 2000x1000 display at the origin with a 30pt menu bar and nothing around it
static const CGRect kDisplay = {{0, 0}, {2000, 1000}};
static const unsigned kAllEdges = EMREdgeLeft | EMREdgeRight | EMREdgeTop | EMREdgeBottom;

static EMRSnapZone zoneAt(CGFloat x, CGFloat y, unsigned edges, bool key) {
    return EMRSnapZoneForPointer(CGPointMake(x, y), kDisplay, 30, edges, key);
}

- (void)testSnapZonePushedAgainstEdges {
    XCTAssertEqual(zoneAt(0, 500, kAllEdges, false), EMRSnapZoneLeftHalf);
    XCTAssertEqual(zoneAt(1999, 500, kAllEdges, false), EMRSnapZoneRightHalf);
    XCTAssertEqual(zoneAt(1000, 0, kAllEdges, false), EMRSnapZoneFill);
    XCTAssertEqual(zoneAt(1000, 999, kAllEdges, false), EMRSnapZoneNone, "no zone along the middle of the bottom edge");
    XCTAssertEqual(zoneAt(0, 20, kAllEdges, false), EMRSnapZoneTopLeft);
    XCTAssertEqual(zoneAt(20, 0, kAllEdges, false), EMRSnapZoneTopLeft);
    XCTAssertEqual(zoneAt(1999, 990, kAllEdges, false), EMRSnapZoneBottomRight);
    XCTAssertEqual(zoneAt(30, 999, kAllEdges, false), EMRSnapZoneBottomLeft);
}

- (void)testSnapZoneNeedsTheEdgeWithoutTheSnapKey {
    XCTAssertEqual(zoneAt(10, 500, kAllEdges, false), EMRSnapZoneNone);
    XCTAssertEqual(zoneAt(300, 500, kAllEdges, false), EMRSnapZoneNone);
    XCTAssertEqual(zoneAt(1000, 15, kAllEdges, false), EMRSnapZoneNone, "inside the menu bar but not at the top");
}

- (void)testSnapZoneIgnoresEdgesSharedWithAnotherDisplay {
    unsigned noLeft = kAllEdges & ~EMREdgeLeft;
    XCTAssertEqual(zoneAt(0, 500, noLeft, false), EMRSnapZoneNone, "the pointer passes on to the display on the left");
    XCTAssertEqual(zoneAt(1999, 500, noLeft, false), EMRSnapZoneRightHalf);
}

- (void)testSnapZoneWithSnapKeyHeld {
    XCTAssertEqual(zoneAt(300, 500, kAllEdges, true), EMRSnapZoneLeftHalf);
    XCTAssertEqual(zoneAt(1700, 500, kAllEdges, true), EMRSnapZoneRightHalf);
    XCTAssertEqual(zoneAt(997, 500, kAllEdges, true), EMRSnapZoneLeftHalf, "just left of center");
    XCTAssertEqual(zoneAt(1000, 500, kAllEdges, true), EMRSnapZoneRightHalf, "center and right of it");
    XCTAssertEqual(zoneAt(1003, 500, kAllEdges, true), EMRSnapZoneRightHalf);
    XCTAssertEqual(zoneAt(997, 15, kAllEdges, true), EMRSnapZoneFill, "the menu bar area wins over the halves");
    XCTAssertEqual(zoneAt(1000, 15, kAllEdges, true), EMRSnapZoneFill, "the menu bar area");
    XCTAssertEqual(zoneAt(100, 80, kAllEdges, true), EMRSnapZoneTopLeft);
    XCTAssertEqual(zoneAt(1900, 950, kAllEdges, true), EMRSnapZoneBottomRight);
    XCTAssertEqual(zoneAt(5000, 500, kAllEdges, true), EMRSnapZoneNone, "pointer on another display");
}

- (void)testSnapZoneFrames {
    CGRect visible = CGRectMake(0, 30, 2001, 901);
    XCTAssertTrue(CGRectEqualToRect(EMRSnapZoneFrame(EMRSnapZoneLeftHalf, visible), CGRectMake(0, 30, 1000, 901)));
    XCTAssertTrue(CGRectEqualToRect(EMRSnapZoneFrame(EMRSnapZoneRightHalf, visible), CGRectMake(1000, 30, 1001, 901)));
    XCTAssertTrue(CGRectEqualToRect(EMRSnapZoneFrame(EMRSnapZoneTopRight, visible), CGRectMake(1000, 30, 1001, 450)));
    XCTAssertTrue(CGRectEqualToRect(EMRSnapZoneFrame(EMRSnapZoneBottomLeft, visible), CGRectMake(0, 480, 1000, 451)));
    XCTAssertTrue(CGRectEqualToRect(EMRSnapZoneFrame(EMRSnapZoneFill, visible), visible));
    XCTAssertTrue(CGRectIsNull(EMRSnapZoneFrame(EMRSnapZoneNone, visible)));
}

- (void)testFlipRectIsItsOwnInverse {
    CGRect cocoa = CGRectMake(100, 50, 400, 300);  // bottom-left origin, primary screen 1000 high
    CGRect global = EMRFlipRect(cocoa, 1000);
    XCTAssertTrue(CGRectEqualToRect(global, CGRectMake(100, 650, 400, 300)));
    XCTAssertTrue(CGRectEqualToRect(EMRFlipRect(global, 1000), cocoa));
}

@end
