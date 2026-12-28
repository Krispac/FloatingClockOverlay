import SwiftUI
import AppKit

// Offscreen snapshot harness. It renders the real SwiftUI views into PNGs
// without opening a window, moving the pointer, or touching the running app's
// settings: the binary has its own UserDefaults domain.

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1
                 ? CommandLine.arguments[1]
                 : "build/snapshots")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let defaults = UserDefaults.standard
defaults.set(false, forKey: "isCollapsed")
defaults.set(false, forKey: "verticalLayout")
defaults.set(4.5, forKey: "dailyWorkLimitHours")
defaults.set(false, forKey: "workStartManual")
defaults.set(
    ["state": "paused", "remaining": 2340.0, "overtime": 0.0],
    forKey: "timerRestore"
)

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.appearance = NSAppearance(named: .darkAqua)

@MainActor
func save<V: View>(_ name: String, _ view: V, width: CGFloat, height: CGFloat, scale: CGFloat = 2) {
    let hosting = NSHostingView(rootView: AnyView(view))
    hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
    hosting.layoutSubtreeIfNeeded()
    hosting.display()

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width * scale),
        pixelsHigh: Int(height * scale),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width, height: height)
    hosting.cacheDisplay(in: hosting.bounds, to: rep)

    guard let data = rep.representation(using: .png, properties: [:]) else {
        print("FAIL png \(name)")
        return
    }
    let url = outDir.appendingPathComponent("\(name).png")
    try? data.write(to: url)
    print("wrote \(url.lastPathComponent) \(rep.pixelsWide)x\(rep.pixelsHigh)")
}

@MainActor
func checkMenu() {
    func menuButton(in view: NSView) -> V2MenuHitButton? {
        if let button = view as? V2MenuHitButton, button.menuAction == .toggleBar { return button }
        return view.subviews.lazy.compactMap { menuButton(in: $0) }.first
    }

    let controller = ClockWindowController(restoresSavedPosition: false)
    guard let window = controller.window, let content = window.contentView else {
        fatalError("Missing clock test window")
    }
    defer { window.orderOut(nil) }
    let screenEdge = NSScreen.screens.map(\.frame.minX).min() ?? 0
    window.setFrameOrigin(NSPoint(x: screenEdge - 2000, y: 0))
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    precondition(!NSScreen.screens.contains { $0.frame.intersects(window.frame) })
    content.layoutSubtreeIfNeeded()
    guard let button = menuButton(in: content) else { fatalError("Missing menu button") }
    let buttonCenter = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: content.superview)
    precondition(content.hitTest(buttonCenter) === button, "Menu button does not receive clicks")
    precondition(button.acceptsFirstMouse(for: nil) && !button.mouseDownCanMoveWindow)

    for attempt in 1...3 {
        button.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(1.1))
        guard let bar = window.childWindows?.first as? V2BarPanel else {
            fatalError("Menu failed to open on attempt \(attempt)")
        }
        precondition(bar.isVisible && bar.alphaValue == 1 && !bar.hidesOnDeactivate)
        precondition(!NSScreen.screens.contains { $0.frame.intersects(bar.frame) })

        if attempt == 2 {
            button.performClick(nil)
        } else {
            V2Action.resetTimer.post()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(!bar.isVisible && bar.parent == nil)
    }
    print("ok   menu opens, stays visible, closes on action or second click, and reopens")

    let start = NSPoint(x: 8, y: 68)
    let target = NSPoint(x: 38, y: 78)
    guard let drag = content.hitTest(start) as? V2PanelDragView else {
        fatalError("Panel background does not receive drag")
    }
    let original = window.frame.origin
    func mouseEvent(_ type: NSEvent.EventType, _ location: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil,
                           eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    drag.mouseDown(with: mouseEvent(.leftMouseDown, start))
    drag.mouseDragged(with: mouseEvent(.leftMouseDragged, target))
    drag.mouseUp(with: mouseEvent(.leftMouseUp, target))
    precondition(abs(window.frame.origin.x - original.x - 30) < 1)
    precondition(abs(window.frame.origin.y - original.y - 10) < 1)
    print("ok   expanded panel moves when its background is dragged")

    func collapseButton(in view: NSView) -> V2MenuHitButton? {
        if let button = view as? V2MenuHitButton, button.menuAction == .collapse { return button }
        return view.subviews.lazy.compactMap { collapseButton(in: $0) }.first
    }
    guard let collapse = collapseButton(in: content) else { fatalError("Missing collapse button") }
    // Collapse clamps the frame to a display; keep the probe hidden first.
    window.orderOut(nil)
    collapse.performClick(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    precondition(!window.isVisible, "Collapsed probe became visible")
    precondition(ClockSettings.shared.isCollapsed)
    ClockSettings.shared.isCollapsed = false
    print("ok   collapse button switches to orb")
}

@MainActor
func renderSnapshots() {
    let s = ClockSettings.shared
    s.dailyWorkLimitHours = 4.5
    s.workStartManual = false

    let now = Date()
    s.workStartOverride = now.addingTimeInterval(-12 * 60)
    s.verticalLayout = false
    save("settings", SettingsView().background(Color(hex: "1E1E1E")), width: 460, height: 760)
    save("panel-timer-paused", V2PanelView(), width: 392, height: 136)
    TimeController.shared.timerReset()
    save("panel-normal", V2PanelView(), width: 392, height: 136)
    save("menu-bar", V2ControlBarView(vertical: false), width: 336, height: 44)
    save("orb-normal", NebulaOrbView(), width: 104, height: 104)
    TimeController.shared.breakStartNow()
    save("panel-break-start", V2PanelView(), width: 392, height: 136)
    TimeController.shared.breakPause()
    save("panel-break-paused", V2PanelView(), width: 392, height: 136)
    TimeController.shared.timerReset()

    s.verticalLayout = true
    save("panel-vertical", V2PanelView(), width: 108, height: 308)
    s.verticalLayout = false

    s.workStartOverride = now.addingTimeInterval(-5 * 3600)
    save("panel-over-limit", V2PanelView(), width: 392, height: 136)
    save("orb-over-limit", NebulaOrbView(), width: 104, height: 104)
    app.appearance = NSAppearance(named: .aqua)
    save("panel-over-limit-light", V2PanelView().background(.white), width: 392, height: 136)
    app.appearance = NSAppearance(named: .darkAqua)
}

var failures = 0
func expect(_ name: String, _ got: Double?, _ want: Double?, tolerance: Double = 0.0001) {
    let ok: Bool
    switch (got, want) {
    case let (g?, w?): ok = abs(g - w) <= tolerance
    case (nil, nil):    ok = true
    default:            ok = false
    }
    if !ok {
        failures += 1
        print("FAIL \(name): got \(String(describing: got)) want \(String(describing: want))")
    } else {
        print("ok   \(name) = \(String(describing: got))")
    }
}

func expectText(_ name: String, _ got: String, _ want: String) {
    if got != want {
        failures += 1
        print("FAIL \(name): got \"\(got)\" want \"\(want)\"")
    } else {
        print("ok   \(name) = \"\(got)\"")
    }
}

expect("parse 4,5",   NumberValue.parse("4,5", range: 1...16, step: 0.5), 4.5)
expect("parse 4.5",   NumberValue.parse("4.5", range: 1...16, step: 0.5), 4.5)
expect("parse 35 clamps to 16", NumberValue.parse("35", range: 1...16, step: 0.5), 16)
expect("parse 0 clamps to 1",   NumberValue.parse("0", range: 1...16, step: 0.5), 1)
expect("parse 4,3 rounds to 4,5", NumberValue.parse("4,3", range: 1...16, step: 0.5), 4.5)
expect("parse junk", NumberValue.parse("abc", range: 1...16, step: 0.5), nil)
expect("parse empty", NumberValue.parse("  ", range: 1...16, step: 0.5), nil)
expectText("format 4,5", NumberValue.format(4.5, step: 0.5), "4,5")
expectText("format 8",     NumberValue.format(8, step: 0.5), "8")
expectText("format 45 min", NumberValue.format(45, step: 1), "45")
expect("elapsed at start",  DialProgress.elapsed(remaining: 2700, total: 2700), 0)
expect("elapsed at half",   DialProgress.elapsed(remaining: 1350, total: 2700), 0.5)
expect("elapsed at end",    DialProgress.elapsed(remaining: 0, total: 2700), 1)
expect("elapsed clamps",    DialProgress.elapsed(remaining: -10, total: 2700), 1)
expect("overtime at start", DialProgress.overtime(0, grace: 900), 0)
expect("overtime at half",  DialProgress.overtime(450, grace: 900), 0.5)

MainActor.assumeIsolated {
    let screens = [CGRect(x: 0, y: 0, width: 1000, height: 800),
                   CGRect(x: 1000, y: 0, width: 1000, height: 800)]
    precondition(V2LayoutMath.screenIndex(windowFrame: CGRect(x: 990, y: 100, width: 392, height: 136), screenFrames: screens) == 1)
    precondition(V2LayoutMath.screenIndex(windowFrame: CGRect(x: 610, y: 100, width: 392, height: 136), screenFrames: screens) == 0)
    precondition(V2LayoutMath.screenIndex(windowFrame: CGRect(x: -2000, y: 0, width: 392, height: 136), screenFrames: screens) == nil)
    print("ok   straddling clock selects the display containing its center")
    let suite = "FCOMigrationProbe.\(UUID().uuidString)"
    let migrationDefaults = UserDefaults(suiteName: suite)!
    defer { migrationDefaults.removePersistentDomain(forName: suite) }
    precondition(ClockSettings.migratedGongEnabled(in: migrationDefaults))
    migrationDefaults.set(false, forKey: "timerSoundEnabled")
    precondition(!ClockSettings.migratedGongEnabled(in: migrationDefaults))
    precondition(migrationDefaults.object(forKey: "gongEnabled") != nil)
    migrationDefaults.set(true, forKey: "gongEnabled")
    precondition(ClockSettings.migratedGongEnabled(in: migrationDefaults))
    migrationDefaults.set(true, forKey: "timerSoundEnabled")
    migrationDefaults.set(false, forKey: "gongEnabled")
    precondition(!ClockSettings.migratedGongEnabled(in: migrationDefaults))
    print("ok   gong migration preserves legacy and prioritizes existing setting")

    precondition(!TimerRunState.idle.orbAnimates)
    precondition(TimerRunState.running.orbAnimates)
    precondition(!TimerRunState.paused.orbAnimates)
    precondition(TimerRunState.finished.orbAnimates)
    precondition(TimerRunState.breakRunning.orbAnimates)
    precondition(!TimerRunState.breakPaused.orbAnimates)
    print("ok   orb animation matches all timer states")
    renderSnapshots()
    checkMenu()
    let timer = TimeController.shared
    timer.updateLidState(false)
    timer.timerReset()
    timer.timerStart()
    timer.updateLidState(true)
    precondition(timer.timerState == .paused && timer.timerRemaining > 0)
    let pausedWork = timer.timerRemaining
    timer.updateLidState(true)
    precondition(timer.timerRemaining == pausedWork)
    timer.timerStart()
    timer.updateLidState(true)
    precondition(timer.timerState == .running)
    timer.updateLidState(false)
    timer.breakStartNow()
    timer.updateLidState(true)
    precondition(timer.timerState == .breakPaused && timer.timerRemaining > 0)
    timer.updateLidState(false)
    precondition(timer.timerState == .breakPaused)
    timer.timerReset()
    print("ok   lid closure pauses work and break; reopening preserves pause")

    let settings = ClockSettings.shared
    settings.workBeforeBreakMinutes = 30
    precondition(timer.timerState == .idle && timer.timerRemaining == 1800)
    settings.workBeforeBreakMinutes = 60
    precondition(timer.timerState == .idle && timer.timerRemaining == 3600)
    timer.timerStart()
    let running = timer.timerRemaining
    settings.workBeforeBreakMinutes = 90
    precondition(timer.timerState == .running && timer.timerRemaining == running)
    timer.timerPause()
    let paused = timer.timerRemaining
    settings.workBeforeBreakMinutes = 45
    precondition(timer.timerState == .paused && timer.timerRemaining == paused)
    timer.timerStart()
    timer.timerPause()
    precondition(timer.timerRemaining <= paused && timer.timerRemaining > paused - 2)
    timer.breakStartNow()
    let onBreak = timer.timerRemaining
    settings.workBeforeBreakMinutes = 25
    precondition(timer.timerState == .breakRunning && timer.timerRemaining == onBreak)
    timer.breakPause()
    let breakPaused = timer.timerRemaining
    settings.workBeforeBreakMinutes = 35
    precondition(timer.timerState == .breakPaused && timer.timerRemaining == breakPaused)
    timer.endBreakEarly()
    precondition(timer.timerState == .idle && timer.timerRemaining == 2100)
    print("ok   work duration updates immediately only while idle")

    let oldWork = settings.workBeforeBreakMinutes
    let oldBreak = settings.breakMinutes
    defer {
        settings.workBeforeBreakMinutes = oldWork
        settings.breakMinutes = oldBreak
        timer.timerReset()
    }
    settings.workBeforeBreakMinutes = 40
    timer.timerStart()
    settings.workBeforeBreakMinutes = 50
    precondition(timer.timerState == .running && timer.timerTotal == 2400)
    timer.timerPause()
    let workRemaining = timer.timerRemaining
    settings.workBeforeBreakMinutes = 80
    precondition(timer.timerTotal == 2400 && timer.timerRemaining == workRemaining)
    precondition(abs(DialProgress.elapsed(remaining: workRemaining, total: timer.timerTotal) - (1 - workRemaining / 2400)) < 0.0001)
    timer.timerStart()
    precondition(timer.timerTotal == 2400)
    settings.breakMinutes = 10
    timer.breakStartNow()
    settings.breakMinutes = 15
    precondition(timer.timerState == .breakRunning && timer.timerTotal == 600)
    timer.breakPause()
    let breakRemaining = timer.timerRemaining
    settings.breakMinutes = 20
    precondition(timer.timerTotal == 600 && timer.timerRemaining == breakRemaining)
    precondition(abs(DialProgress.remaining(breakRemaining, total: timer.timerTotal) - breakRemaining / 600) < 0.0001)
    timer.breakResume()
    precondition(timer.timerTotal == 600)
    timer.timerReset()
    precondition(timer.timerTotal == 4800)
    timer.breakStartNow()
    precondition(timer.timerTotal == 1200)
    timer.timerReset()
    print("ok   active and paused rings retain their starting duration; new timers use new settings")
}

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("all checks passed")
