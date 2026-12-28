# Floating Clock Overlay — personal v2 fork

Always-on-top macOS clock for work hygiene: three dials show **work time**,
**time to the next break / break countdown**, and the **current time**.
The v2 interface follows `~/Desktop/Zegar v2/HANDOFF-zegar-v2.md`: Oxanium
digits, dark sapphire translucent panels, and a control bar opened from a
discreet menu button between the timer and clock dials.

The upstream project was created by **Yousa Bin Sadeque** and is distributed
under the source-available licence in [LICENSE](LICENSE). This fork keeps the
upstream licence and adds the personal v2 interface and work/break model.

## What v2 does

- One panel in horizontal (392 × 136 pt) or vertical (108 × 308 pt) layout.
- Work dial: elapsed work today, rounded **down** to full 15 minutes, plus the
  start time. The start time stays visible during a break; the break state is
  shown on the timer dial.
- Timer dial: click to start / pause / resume, and during a break to pause or
  resume the break. Each click that changes the state gives a quick press-in
  and spring-back, so the click reads as registered. When the dial reaches
  zero, click again to begin the break. The red grace counter counts up from
  zero and keeps running after 15 minutes, so the delay is always visible;
  the overdue gong still fires when that window ends.
- Double-click the timer dial to open its reset panel. **Reset pracy** restores
  the configured work interval from Settings without starting it. **Reset
  przerwy** (green, same green as the break ring) switches the clock into break
  mode and starts a fresh break right away, from work or from an ongoing break.
  Start the work timer manually when ready.
- A long press on the break dial for one second ends the break early.
- Closing the MacBook lid pauses an active work or break timer. Resume it
  manually after opening the lid.
- Clock dial: current `HH:mm`.
- Drag the panel background to move the expanded clock. The circular button
  between the work and timer dials collapses it directly to the orb.
- The small hamburger button between the timer and clock dials, on the dials'
  bottom line, opens the control bar; clicking an action, the button again, or
  anywhere outside closes it.
  The bar is attached to the clock window and opens on the side with room
  for it. Changing Spaces dismisses it.
- The work timer ring grows with time spent; the break ring shrinks as the
  break counts down. The grace ring grows with time spent.
- Right-clicking the clock opens the same actions as a native context menu.
- A collapsed clock becomes a softly asymmetric nebula orb with a stable,
  gently morphing outline and slowly flowing light. Click the orb to expand;
  drag it to move it without expanding. Expanding keeps the orb’s centre, so
  repeated collapse/expand does not make the panel drift. The orb is vivid
  blue while the timer runs and neutral gray while the timer is idle, so the
  colour itself says whether work is counting.
- The small dial labels and base rings adapt to light and dark appearances, so
  they stay readable on both silver and dark backgrounds.
- The clock remembers its display and position across relaunch and sleep/wake.
- Click-through is off by default in v2 and toggled globally with **⌥⌘P**.
  While click-through is on, the expanded clock is dimmed and ignores clicks;
  the collapsed orb stays clickable so it can still be expanded. The menu bar
  item remains a fallback.

## Controls

Open the bar with the small hamburger button in the valley between the timer
and clock dials. It contains, from left / top:

| Icon | Action |
|---|---|
| circular arrow | Reset the timer to the ready state |
| split rectangle | Toggle horizontal / vertical layout |
| two displays | Move the clock to the next display, keeping its relative spot |
| arrow to line | Snap to the top-centre (horizontal) or right-centre (vertical) |
| cursor with rays | Toggle click-through (⌥⌘P) |
| sliders | Open Settings |
| dashed circle | Collapse to the nebula orb (click the orb to expand) |
| xmark | Quit the app |

## Settings

- Daily work limit (default 8 h)
- Work interval before a break (default 45 min)
- Grace window before the second alarm (default 15 min)
- Break length (default 5 min)
- Break colour: green or yellow
- Gong on/off and volume
- Optional gong at the end of a break (off by default)
- Manual work-start time for today only; tomorrow returns to the automatic
  first-wake/display-on start
- Launch at login

The start time shown under the work dial is clickable. The popover offers
**Ustaw** and **Od teraz**.

When the work time passes the daily limit, the collapsed orb and the work
dial glow softly red (the same red used when the timer finishes).

## Build

Requirements: macOS 12+, Xcode 14+.

```sh
cd /Users/krzysiek/Developer/Codex/IT/.artifacts/FloatingClockOverlay

xcodebuild \
  -project FloatingClockOverlay.xcodeproj \
  -scheme FloatingClockOverlay \
  -configuration Debug \
  -derivedDataPath /tmp/fco-build \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Or use `make build`. The app bundle is written to the derived data path.

### Test without touching the installed app

Use a separate copy with a unique bundle identifier and keep the window
offscreen. Do not launch test windows on the owner's working display.

```sh
TEST=/tmp/fco-test-$(date +%H%M%S)
mkdir -p "$TEST"
ditto "/tmp/fco-build/Build/Products/Debug/FloatingClockOverlay.app" \
  "$TEST/FloatingClockOverlay.app"
plutil -replace CFBundleIdentifier \
  -string com.example.FCOV2Probe \
  "$TEST/FloatingClockOverlay.app/Contents/Info.plist"
codesign --force --deep --sign - "$TEST/FloatingClockOverlay.app"
```

Test builds must not request notification permission, register the status
item, or show a window on screen. The repository no longer contains a debug
capture harness; add one only in a disposable copy and remove it before commit.

## Install and rollback

```sh
make install-release
```

The release is installed into `~/Applications/FloatingClockOverlay.app`; no
administrator password is required.

Before replacing a running version, preserve the current timer state. The app
consumes a one-shot `timerRestore` dictionary from `UserDefaults`:

```sh
defaults write com.example.FloatingClockOverlay timerRestore -dict
defaults write com.example.FloatingClockOverlay timerRestore -dict-add state -string running
defaults write com.example.FloatingClockOverlay timerRestore -dict-add remaining -float 1234
defaults write com.example.FloatingClockOverlay timerRestore -dict-add overtime -float 0
```

Rollback is the previous Git commit: check it out, rebuild and install. The
workspace intentionally keeps no `.app` backups, DMGs or derived-data folders.
After deployment, remove temporary builds and test copies.

## Project structure

```
FloatingClockOverlay/
├── AppDelegate.swift              status bar, ⌥⌘P hotkey, app lifecycle
├── ClockWindowController.swift    window, click menu bar, positions, sleep/wake
├── ClockV2View.swift              v2 panel, dials, orb, control bar
├── V2LayoutMath.swift             edge-aware bar placement
├── ClockSettings.swift            v2 settings and work-start model
├── TimeController.swift           timer, grace window, break, gong
├── SettingsView.swift             v2 settings window
├── SettingsWindowController.swift
├── Resources/OxaniumRoman-Regular.ttf
└── Resources/OFL-Oxanium.txt
```

The bundled Oxanium font is licensed under the SIL Open Font License; the
licence text ships inside the app bundle.

## Testing without touching the desktop

`make snapshots` compiles the SwiftUI views into a small offscreen binary,
renders them to PNGs in `build/snapshots/` (settings, normal panel, over-limit
panel, orb) and runs checks for the number fields (comma decimals, clamping,
half-hour rounding). It also exercises the menu button and bar in offscreen
windows. The harness uses its own `UserDefaults` domain and leaves the pointer
and installed app's settings alone.

## Notes

- The upstream auto-updater and install tracker are disabled in this fork
  (`ForkConfig.disablesUpstreamServices`).
- Work-start detection reads `pmset -g log` and prefers the first display-on
  of the day, falling back to wake/boot. A machine left awake overnight no
  longer starts the clock at midnight; the start is corrected when the display
  comes on or the app relaunches.
- Timer and break state live in memory; `timerRestore` is only the handoff
  used when replacing the app during an active timer.

---

Upstream: [FloatingClockOverlay](https://github.com/yousabinsadeque/FloatingClockOverlay)
by Yousa Bin Sadeque.
