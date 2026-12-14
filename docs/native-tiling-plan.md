# Plan: macOS window tiling (⌥-drag snap) with Easy Move+Resize drags

> **Status:** Phase 0 and the Phase 1 (A1) spike, including a configurable snap key, are implemented behind the
> `Native Drag (macOS Tiling)` menu toggle (off by default). The logic tests pass. The Phase 1 checklist below
> still has to be run by hand on real hardware. Implementation: `easy-move-resize/EMRAppDelegate.m`
> (`myCGEventCallback`, `findTitleBarGrabPoint`), `easy-move-resize/EMRDragLogic.h`, and the tests in
> `easy-move-resizeTests/EMRDragLogicTest.m`. Diagnostics are logged to Console with the prefix `EMR native drag:`.
>
> **Update:** A1 works, but testing showed a flaw that rules it out as the main path. macOS picks the tile
> from the *event location*, which A1 moves to the title-bar grab point. That point can be hundreds of
> px from the real pointer (logged offsets such as `(-821, -536)`), and the window follows it, so the
> offset can't be removed. Option **B** is therefore implemented as `Snap to Screen Zones`:
> - zones are picked from the real pointer (`EMRSnapZoneForPointer` in `EMRDragLogic.h`);
> - the preview is our own overlay (`EMRSnapOverlay`);
> - on release the frame is set through Accessibility.
>
> Native Drag stays available as an alternative, and the two are mutually exclusive.

## Goal

While moving a window with the Easy Move+Resize gesture (currently `⌘ + left-drag`
on this machine, `ModifierFlags = CMD` in the `userPrefs` defaults), pressing ⌥
should do what it does during a normal title-bar drag on macOS 15+: show the
tiling preview, and tile the window to that area when the mouse is released.

## What happens today, and why

### 1. The move stops when ⌥ is pressed (bug in this repo)

`myCGEventCallback` (`easy-move-resize/EMRAppDelegate.m:69-80`) runs the modifier
check on **every** event, including `LeftMouseDragged` and `LeftMouseUp`, not only
on `LeftMouseDown`:

```objc
int ignoredKeysMask = (Shift | Command | AlphaShift | Alternate | Control | SecondaryFn) ^ keyModifierFlags;
if (flags & ignoredKeysMask) return event;   // "extra modifier → not for us"
```

With the trigger set to `CMD`, `ignoredKeysMask` contains ⌥. When ⌥ goes down
during a drag:

- every later drag event fails the check and goes straight to the app under the
  cursor. That app never got the `mouseDown`, because we swallowed it, so the
  window stops moving.
- the `mouseUp` also goes through unhandled, so `tracking` is never reset and the
  app gets a mouse-up with no matching mouse-down.

Releasing ⌘ in the middle of a drag causes the same problem through the check at
line 70.

### 2. Even with the bug fixed, no tiling preview would appear (architecture limit)

The app moves windows by writing `kAXPositionAttribute` through the Accessibility
API (`EMRAppDelegate.m:160-161`). Each write is just a programmatic
"set position". macOS tiling (WindowManager/Dock) only reacts to a real
**window-server drag session**, which is what a title-bar drag creates. AX
writes never start one. So you cannot get the native preview just by letting ⌥
through. The move has to become a real window drag, or we have to draw the
preview ourselves.

Two 2026 open-source tools say they have solved exactly this. That is good
evidence that it can be done, but **none of it has been checked on this machine
yet**:

- **AnyDrag** (GPL-3, *do not copy code*: this repo is MIT). It rewrites the
  mouse-event coordinates into the window's title-bar area, so the window
  server does a normal title-bar drag. Its README says `fn + ⌥ + drag` gives
  native tiling.
- **WindowShift** (Apache-2.0). It calls the private SkyLight function
  `SLSDragWindowRelativeToMouse` to start a real drag of a window by ID. It
  needs a genuinely held mouse button (it uses a hidden panel that receives a
  rewritten mouse-down) and the Screen Recording permission. It strips the
  trigger modifiers from the events it emits, so "⌥ alone at release" means
  macOS tiling.

## Options

| | Approach | Native preview and tile state | API | Main risks |
|---|---|---|---|---|
| **A1** | Rewrite events into a title-bar drag | Yes | Public (CGEventTap) | Finding a draggable title-bar point (Chrome/Electron/toolbars/tabs/untitled windows); the cursor may visibly jump by the grab offset; ⌘-click on a title shows the path menu in Finder etc. |
| **A2** | Private `SLSDragWindowRelativeToMouse` | Yes, works for any window | Private SkyLight + private `_AXUIElementGetWindow` | Unknown signature (must be reverse-engineered); Screen Recording permission; can break in any macOS update; most moving parts |
| **B** | Own overlay plus AX frame on drop | Look-alike only (no "return to previous size", no tile groups) | Public | Re-implementing the zones (halves, quarters, fill, menu-bar, multi-display, margins from `com.apple.WindowManager`) |
| **B+** | B, but on drop press the native `Window ▸ Move & Resize` item through AX | Native tile state; preview is ours | Public AX | Only works for frontmost Cocoa apps that have the standard Window menu; item identifiers (`_zoomLeft:` etc.) not yet verified |
| **0** | `defaults write -g NSWindowShouldDragOnGesture -bool YES` (built-in ⌃⌘-drag) | Probably (it is a native drag) | none | Fixed to ⌃⌘, AppKit apps only. Useful as a 1-minute reference test, not as a solution |

**Recommendation:** do Phase 0 now. Then spike A1, because it uses only public
APIs and is the smallest change to how the app works. Move to A2 if title-bar
detection or the cursor jump turns out to be unacceptable. Keep the current AX
move as the fallback in every case. B/B+ is the safe option if both spikes fail.

## Phase 0: keep drags alive when modifiers change (small, do regardless)

Changes in `EMRAppDelegate.m`:

1. Only apply the modifier checks (required flags plus `ignoredKeysMask`) to
   `LeftMouseDown` and the resize-down event.
2. While `tracking > 0`, handle `*MouseDragged` and `*MouseUp` whatever the
   current flags are.
3. Always reset `tracking` (and `window`) on the matching mouse-up, and swallow
   only the mouse-ups whose mouse-down we swallowed.
4. Optional: pull the "should we start a session?" decision into a pure function
   and unit-test it next to `EMRPreferencesTest.m`.

Result: pressing or releasing ⌥/⌘ mid-drag no longer freezes the window. There
is still no tiling, for the reason in section 2.

## Phase 1: spike A1, native title-bar drag (1–2 days, go/no-go)

Flow for a move gesture (left button, trigger modifiers, not `resizeOnly`):

1. **mouseDown at P**: find the window as we do today, and read its AX
   position/size.
   - Pick a grab point `G` in the title bar: `y = top + ~12pt`,
     `x = clamp(P.x, left + 90, right - 90)` (this avoids the traffic lights and
     edge resize zones).
   - Check `G` with `AXUIElementCopyElementAtPosition`. Accept it if it hits the
     window itself or a non-actionable title-bar/toolbar group. Otherwise try a
     few other x positions, and if none work, **fall back to the current AX
     move**.
   - Store the offset `O = G - P`.
   - Rewrite the event: `CGEventSetLocation(event, G)`, strip the trigger
     modifiers from its flags, and **pass it through** instead of returning
     `NULL`.
2. **mouseDragged at C**: rewrite the location to `C + O`, set flags to
   `(original flags & ~trigger) | (⌥ if held)`, and pass it through. Stop
   calling AX `setPosition`.
3. **mouseUp**: rewrite it the same way and pass it through, then end the session.
   *Implemented without a cursor warp-back.* The pointer position is tracked from event deltas, so the
   rewritten locations are correct whether or not the visible cursor follows them. Whether a warp-back
   is needed is decided by the checklist below.
4. Never swallow `kCGEventFlagsChanged`, because the tiling UI must see ⌥ going down and up. The tap
   does observe these events, but only to rewrite the snap key into ⌥ during a native drag.

Things the spike must answer (test with Finder, Safari, Notes, Terminal, Chrome,
VS Code/Electron, a window with a unified toolbar, and multiple displays):

- [ ] Does ⌥ mid-drag show the native preview, and does a drop tile the window?
      Try it with ⌘ still held and with ⌘ already released.
- [ ] Does a plain edge-drag tile when "Drag windows to screen edges to tile" is
      on?
- [ ] Does the cursor jump to the title bar? If it does, is warping back on
      mouse-up good enough, or is that a no-go?
- [ ] Does the app under the cursor ever get a stray click (text selection,
      button press)?
- [ ] Is the movement smoother than the AX path? It should be: there is no
      per-frame IPC.
- [ ] Do Bring-to-front, disabled apps, and background windows (⌘-drag without
      activating) still work?

**Go** if the first three items behave well for the common Cocoa apps and the
fallback covers the rest. **No-go** means moving to A2.

## Phase 2 (only if A1 is a no-go): spike A2, SkyLight drag

- Load `SLSDragWindowRelativeToMouse` and `_AXUIElementGetWindow` at runtime
  with `dlsym` (no link-time dependency). Work out the signature by probing, or
  by studying WindowShift, which is Apache-2.0 so studying and attributing is
  fine.
- A real button must be held: add a resident 1×1 invisible `NSPanel`, move it
  under the cursor at mouse-down, and turn the first drag event into a
  `mouseDown` on that panel before handing off.
- Ask for the Screen Recording permission. If it is missing (the call "succeeds"
  but nothing moves), detect that empirically and fall back to the AX move.
- Possibly switch to a session-level, tail-appended tap so that third-party
  snappers (Rectangle/Magnet) still see the real press. The repo currently uses
  `kCGHIDEventTap` + head insert.

## Optional: use a different snap key than ⌥ (e.g. Shift)

macOS has no setting for which key triggers tiling. `com.apple.WindowManager`
only has the on/off switch `EnableTilingOptionAccelerator`, and ⌥ is
hard-wired. Because we control the events during our own drag, though, we can
**turn the chosen key into ⌥** for the length of the gesture:

- **With A1 (event rewriting):** while a session is active and Shift is held,
  emit the rewritten drag/up events with `(flags & ~(trigger | Shift)) | ⌥`.
  When Shift goes down or up, also post a synthetic ⌥ down/up
  (`kCGEventFlagsChanged`, keycode 58) so the system-wide modifier state
  matches. Which of the two the tiling code reads (the event flags or the
  global modifier state) is unknown, so the spike should test both.
- **With A2 (SkyLight drag):** the window server follows the real event
  stream, so only the synthetic ⌥ down/up applies. Same test.
- **With B/B+ (own overlay):** easy, because any key can trigger our own
  preview.
- **Risks:** a stuck synthetic ⌥ if the session ends abnormally. Always post the
  ⌥ release on mouse-up, on tap timeout/disable, and when the session becomes
  inactive. Also, the app under the cursor sees ⌥ while Shift is held, which
  doesn't matter because it isn't receiving the drag.
- Real ⌥ keeps working too, provided ⌥ is not the trigger key.
- **Setting:** a "Snap key" menu item (⌥ / ⇧ / ⌃ / fn), excluding whatever is in
  the trigger combo. It needs Phase 0, because Shift currently also cancels the
  drag through `ignoredKeysMask`.

## Phase 3: polish and ship

- Menu toggle: "Use native window drag (enables macOS tiling)". Default on for
  macOS 15+; old behaviour otherwise or when the toggle is off.
- If a trigger combo includes ⌥, the ⌥-tiling accelerator can't be told apart
  from the trigger. Document this, or warn in the menu.
- If `com.apple.WindowManager EnableTilingOptionAccelerator = 0`, ⌥ does
  nothing; say so in the README.
- Resize (right/middle drag) keeps the current AX path. Tiling only applies to
  moves.
- README: update the usage section.

## Feasibility verdict

- **Moving no longer stopping on ⌥**: certainly feasible, small change (Phase 0).
- **Native tiling preview from an anywhere-in-window drag**: likely feasible.
  It is *impossible* with the current AX-only movement, but two published tools
  report doing it, one with public APIs (A1) and one with a private API (A2).
  The unknowns (cursor behaviour, title-bar hit-testing per app, whether ⌘ held
  together with ⌥ suppresses tiling) can only be settled by the Phase 1 spike on
  real hardware.
- **Fallback (B/B+)**: fully feasible with public APIs, but it gives a
  look-alike rather than the system feature.
