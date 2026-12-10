import AppKit
import SwiftUI
import Combine

// MARK: - Windows

final class V2ClockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class V2BarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}

final class V2HostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Controller

final class ClockWindowController: NSWindowController, NSWindowDelegate {
    private let s = ClockSettings.shared
    private let tc = TimeController.shared
    private var cancellables = Set<AnyCancellable>()

    private var barPanel: V2BarPanel?
    private var barTimer: Timer?
    private var outsideClickMonitors: [Any] = []
    private var barShown = false
    private var barShownSince = Date.distantPast

    private var isRestoringPosition = false
    private var ignoreSystemPositionSaves = false
    private var pendingSavedScreenRestore = false
    private var positionRestoreTimer: Timer?
    private var previousTimerState: TimerRunState = .idle
    private var expandedCenter: CGPoint?
    private var collapsedCenter: CGPoint?

    private let restoresSavedPosition: Bool
    private var barLayoutIsVertical: Bool?
    private var barIsRightOfClock = true

    init(restoresSavedPosition: Bool = true) {
        self.restoresSavedPosition = restoresSavedPosition
        let window = V2ClockWindow(
            contentRect: NSRect(origin: .zero, size: V2.Size.panelHorizontal),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        configureWindow()
        setupObservers()
        setupSystemObservers()
        restoreInitialPosition()
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Setup

    private func configureWindow() {
        guard let window = window else { return }
        window.delegate = self
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = !s.isCollapsed
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isMovableByWindowBackground = !s.isCollapsed
        window.ignoresMouseEvents = false
        window.alphaValue = 1
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = V2HostingView(rootView: ClockV2RootView())

        let size = panelSize()
        window.setContentSize(size)
        window.minSize = NSSize(width: V2.Size.orbWindow, height: V2.Size.orbWindow)
        window.maxSize = NSSize(width: 2000, height: 2000)
    }

    private func setupObservers() {
        s.$isVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self else { return }
                if visible {
                    self.window?.orderFrontRegardless()
                } else {
                    self.hideBar()
                    self.window?.orderOut(nil)
                }
            }
            .store(in: &cancellables)

        s.$isCollapsed
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] collapsed in self?.applyCollapsed(collapsed) }
            .store(in: &cancellables)

        s.$verticalLayout
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyLayoutChange() }
            .store(in: &cancellables)

        // The clock ticker also keeps the bar watchdog alive when the app is
        // in the background and its own timer gets throttled.
        V2ClockTicker.shared.$now
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.barTick() }
            .store(in: &cancellables)

        s.$isClickThrough
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyAppearance() }
            .store(in: &cancellables)

        tc.$timerState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.handleTimerStateChange(state)
                self.applyAppearance()
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .v2Action)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let raw = note.object as? String, let action = V2Action(rawValue: raw) else { return }
                self?.perform(action)
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .moveToPreset)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let preset = note.object as? ClockSettings.PositionPreset else { return }
                self?.moveToPreset(preset)
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .switchScreen)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.moveToNextScreen() }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .toggleClickThrough)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.s.isClickThrough.toggle() }
            .store(in: &cancellables)

        startBarWatchdog()
    }

    private func setupSystemObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(bringToFront),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAppResignActive),
            name: NSApplication.didResignActiveNotification, object: nil
        )
        guard restoresSavedPosition else { return }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleDidWake),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleScreensDidWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
    }

    // MARK: - Actions

    private func perform(_ action: V2Action) {
        if action == .toggleBar {
            toggleBar()
            return
        }
        hideBar()
        switch action {
        case .toggleBar:
            break
        case .resetTimer:
            tc.timerReset()
        case .toggleLayout:
            s.verticalLayout.toggle()
        case .switchScreen:
            moveToNextScreen()
        case .center:
            moveToPreset(s.verticalLayout ? .rightCenter : .topCenter)
        case .toggleClickThrough:
            s.isClickThrough.toggle()
        case .settings:
            NotificationCenter.default.post(name: .openSettings, object: nil)
        case .collapse:
            collapseToOrb()
        case .expand:
            expandFromOrb()
        case .close:
            NotificationCenter.default.post(name: .quitApp, object: nil)
        }
    }

    private func collapseToOrb() {
        guard let window, !s.isCollapsed else { return }
        expandedCenter = CGPoint(x: window.frame.midX, y: window.frame.midY)
        collapsedCenter = nil
        window.isMovableByWindowBackground = false
        s.isCollapsed = true
    }

    private func expandFromOrb() {
        guard let window, s.isCollapsed else { return }
        collapsedCenter = CGPoint(x: window.frame.midX, y: window.frame.midY)
        s.isCollapsed = false
    }

    @objc private func bringToFront() {
        guard s.isVisible else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.window?.orderFrontRegardless()
        }
    }

    // MARK: - Layout

    private func panelSize() -> NSSize {
        if s.isCollapsed { return NSSize(width: V2.Size.orbWindow, height: V2.Size.orbWindow) }
        return s.verticalLayout ? V2.Size.panelVertical : V2.Size.panelHorizontal
    }

    private func applyLayoutChange() {
        guard let window, !s.isCollapsed else { return }
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        resize(around: center)
    }

    private func resize(around center: CGPoint) {
        guard let window else { return }
        hideBar()
        isRestoringPosition = true
        window.setContentSize(panelSize())
        var origin = NSPoint(x: center.x - window.frame.width / 2,
                             y: center.y - window.frame.height / 2)
        let screen = screenContaining(center) ?? nearestScreen(to: center) ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            origin.x = min(max(origin.x, vf.minX), max(vf.minX, vf.maxX - window.frame.width))
            origin.y = min(max(origin.y, vf.minY), max(vf.minY, vf.maxY - window.frame.height))
        }
        window.setFrameOrigin(origin)
        isRestoringPosition = false
        savePosition(force: true)
    }

    private func applyCollapsed(_ collapsed: Bool) {
        guard let window else { return }
        hideBar()
        window.isMovableByWindowBackground = !collapsed
        let current = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let center = collapsed ? (expandedCenter ?? current) : (collapsedCenter ?? current)
        resize(around: center)
        expandedCenter = nil
        collapsedCenter = nil
        applyAppearance()
    }

    // MARK: - Appearance / click-through

    private func applyAppearance() {
        guard let window else { return }
        let interactionRequired = tc.timerState == .finished || tc.isOnBreak
        let passThrough = s.isClickThrough && !interactionRequired && !s.isCollapsed
        window.isMovableByWindowBackground = !s.isCollapsed
        window.hasShadow = !s.isCollapsed
        window.ignoresMouseEvents = passThrough
        if s.isCollapsed {
            window.alphaValue = s.isClickThrough ? 0.90 : 1.0
        } else {
            window.alphaValue = (s.isClickThrough && !interactionRequired) ? 0.86 : 0.92
        }
        if passThrough { hideBar() }
    }

    // MARK: - Click menu bar

    private func startBarWatchdog() {
        barTimer?.invalidate()
        barTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.barTick()
        }
        RunLoop.main.add(barTimer!, forMode: .common)
    }

    /// The bar opens from the panel's menu button and stays open until an
    /// action or a click outside. The watchdog only hides it when its context
    /// disappears and brings it back if the window server parked it.
    private func barTick() {
        guard barShown else { return }
        guard !V2UIState.shared.suppressesBar,
              let window, s.isVisible, !s.isCollapsed, !s.isClickThrough,
              window.isVisible, window.isOnActiveSpace else {
            hideBar()
            return
        }
        ensureBarIsActuallyVisible()
    }

    private func toggleBar() {
        if barShown { hideBar() } else { showBar() }
    }

    private func installOutsideClickMonitors() {
        removeOutsideClickMonitors()
        let handler: (NSEvent) -> Void = { [weak self] _ in
            guard let self else { return }
            let point = NSEvent.mouseLocation
            if let bar = self.barPanel, bar.frame.contains(point) { return }
            if let window = self.window, window.frame.contains(point) { return }
            self.hideBar()
        }
        if let local = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
            handler: { event in
                handler(event)
                return event
            }
        ) {
            outsideClickMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
            handler: handler
        ) {
            outsideClickMonitors.append(global)
        }
    }

    private func removeOutsideClickMonitors() {
        for monitor in outsideClickMonitors {
            NSEvent.removeMonitor(monitor)
        }
        outsideClickMonitors.removeAll()
    }

    /// A display switch, another Space or an interrupted fade can leave the
    /// panel "shown" in our state while the window server keeps it invisible.
    /// Then every hover is a no-op until relaunch.
    private func ensureBarIsActuallyVisible() {
        guard Date().timeIntervalSince(barShownSince) >= 0.5 else { return }
        guard let bar = barPanel else { barShown = false; return }
        if !bar.isVisible || !bar.isOnActiveSpace || bar.alphaValue < 0.9 {
            barShown = false
            showBar()
        }
    }

    private func showBar() {
        guard !barShown else { return }
        let vertical = s.verticalLayout
        let size = vertical ? V2.Size.barVertical : V2.Size.barHorizontal

        if barPanel == nil {
            let panel = V2BarPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            barPanel = panel
        }
        guard let bar = barPanel else { return }
        if barLayoutIsVertical != vertical || bar.contentView == nil {
            bar.contentView = V2HostingView(rootView: V2ControlBarView(vertical: vertical))
            barLayoutIsVertical = vertical
        }
        // Reasserting the behaviour also pulls a panel back that the window
        // server parked on another Space.
        bar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        if bar.frame.size != size { bar.setContentSize(size) }

        let target = barOrigin(for: size, vertical: vertical)
        let toward: NSPoint
        if vertical {
            toward = NSPoint(x: target.x + (barIsRightOfClock ? -6 : 6), y: target.y)
        } else {
            toward = NSPoint(x: target.x, y: target.y + (isBarBelowClock ? 6 : -6))
        }
        bar.setFrameOrigin(toward)
        bar.alphaValue = 0
        bar.orderFrontRegardless()
        barShown = true
        barShownSince = Date()
        installOutsideClickMonitors()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            bar.animator().alphaValue = 1
            bar.animator().setFrameOrigin(target)
        }
    }

    private var lastBarWasBelow = true
    private var isBarBelowClock: Bool { lastBarWasBelow }

    private func hideBar() {
        removeOutsideClickMonitors()
        barShownSince = .distantPast
        guard let bar = barPanel, barShown else { return }
        barShown = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            bar.animator().alphaValue = 0
        } completionHandler: {
            if !self.barShown { bar.orderOut(nil) }
        }
    }

    private func barOrigin(for size: NSSize, vertical: Bool) -> NSPoint {
        guard let window, let screen = window.screen ?? NSScreen.main else { return .zero }
        let placement = V2LayoutMath.barPlacement(
            windowFrame: window.frame,
            visibleFrame: screen.visibleFrame,
            barSize: size,
            vertical: vertical
        )
        lastBarWasBelow = placement.below
        barIsRightOfClock = placement.right
        return placement.origin
    }

    // MARK: - Timer state

    private func handleTimerStateChange(_ state: TimerRunState) {
        let previous = previousTimerState
        previousTimerState = state
        guard s.isCollapsed, state != previous else { return }
        if state == .finished || state == .breakRunning {
            expandFromOrb()
        }
    }

    // MARK: - Position persistence (kept from 1.4.1: it survives sleep/wake)

    private var hasSavedPosition: Bool { UserDefaults.standard.object(forKey: "windowX") != nil }

    private func restoreInitialPosition() {
        guard let window else { return }
        if restoresSavedPosition, restoreToSavedScreen(window, allowClamp: true) { return }
        if restoresSavedPosition, s.windowScreenID != 0 || !s.windowScreenName.isEmpty {
            restoreFallback(window)
            beginSavedScreenRestore()
        } else {
            restoreFallback(window)
        }
    }

    private func restoreToSavedScreen(_ window: NSWindow, allowClamp: Bool = false) -> Bool {
        guard s.windowScreenID != 0 || !s.windowScreenName.isEmpty,
              let targetScreen = savedScreen() else { return false }
        var origin = NSPoint(x: targetScreen.frame.origin.x + s.windowScreenOffsetX,
                             y: targetScreen.frame.origin.y + s.windowScreenOffsetY)
        let targetFrame = NSRect(origin: origin, size: window.frame.size)
        if !targetScreen.visibleFrame.intersects(targetFrame) {
            guard allowClamp else { return false }
            let vf = targetScreen.visibleFrame
            origin.x = min(max(origin.x, vf.minX), max(vf.minX, vf.maxX - targetFrame.width))
            origin.y = min(max(origin.y, vf.minY), max(vf.minY, vf.maxY - targetFrame.height))
        }
        suppressPositionSaves()
        isRestoringPosition = true
        window.setFrameOrigin(origin)
        isRestoringPosition = false
        if s.windowScreenName != targetScreen.localizedName {
            s.windowScreenName = targetScreen.localizedName
        }
        let targetID = Self.displayID(of: targetScreen)
        if targetID != 0, s.windowScreenID != targetID { s.windowScreenID = targetID }
        PositionLog.write("restored to \(targetScreen.localizedName) origin=\(Int(origin.x)),\(Int(origin.y))")
        return true
    }

    private func restoreFallback(_ window: NSWindow) {
        if hasSavedPosition {
            let frame = NSRect(origin: NSPoint(x: s.windowX, y: s.windowY), size: window.frame.size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
                isRestoringPosition = true
                window.setFrameOrigin(frame.origin)
                isRestoringPosition = false
                return
            }
        }
        suppressPositionSaves()
        moveToPreset(.topCenter, save: false)
    }

    private func beginSavedScreenRestore() {
        guard s.windowScreenID != 0 || !s.windowScreenName.isEmpty else { return }
        pendingSavedScreenRestore = true
        positionRestoreTimer?.invalidate()
        let started = Date()
        positionRestoreTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.restoreSavedWindowPositionIfPossible() {
                self.finishSavedScreenRestore()
            } else if Date().timeIntervalSince(started) >= 60 {
                timer.invalidate()
                PositionLog.write("gave up waiting after 60s; connected=\(PositionLog.screenSummary())")
            }
        }
        if restoreSavedWindowPositionIfPossible() { finishSavedScreenRestore() }
    }

    private func finishSavedScreenRestore() {
        pendingSavedScreenRestore = false
        positionRestoreTimer?.invalidate()
        positionRestoreTimer = nil
    }

    private func suppressPositionSaves() { ignoreSystemPositionSaves = true }

    @discardableResult
    private func restoreSavedWindowPositionIfPossible() -> Bool {
        guard let window else { return true }
        if restoreToSavedScreen(window, allowClamp: true) { return true }
        guard s.windowScreenID == 0 && s.windowScreenName.isEmpty else { return false }
        let saved = NSRect(origin: NSPoint(x: s.windowX, y: s.windowY), size: window.frame.size)
        if hasSavedPosition,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            suppressPositionSaves()
            isRestoringPosition = true
            window.setFrameOrigin(saved.origin)
            isRestoringPosition = false
            return true
        }
        suppressPositionSaves()
        clampToScreen(window)
        return true
    }

    func savePosition(force: Bool = false) {
        guard let window else { return }
        if !force && (pendingSavedScreenRestore || ignoreSystemPositionSaves) { return }
        let origin = window.frame.origin
        s.windowX = origin.x
        s.windowY = origin.y
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        if let screen = screenContaining(center) ?? nearestScreen(to: center) {
            let sf = screen.frame
            s.windowScreenID = Self.displayID(of: screen)
            s.windowScreenOffsetX = origin.x - sf.origin.x
            s.windowScreenOffsetY = origin.y - sf.origin.y
            s.windowScreenName = screen.localizedName
        }
        UserDefaults.standard.synchronize()
    }

    private func clampToScreen(_ window: NSWindow) {
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let screen = screenContaining(center) ?? nearestScreen(to: center) else { return }
        let vf = screen.visibleFrame
        var frame = window.frame
        frame.origin.x = min(max(frame.origin.x, vf.minX), max(vf.minX, vf.maxX - frame.width))
        frame.origin.y = min(max(frame.origin.y, vf.minY), max(vf.minY, vf.maxY - frame.height))
        suppressPositionSaves()
        window.setFrameOrigin(frame.origin)
    }

    private func savedScreen() -> NSScreen? {
        if s.windowScreenID != 0,
           let byID = NSScreen.screens.first(where: { Self.displayID(of: $0) == s.windowScreenID }) {
            return byID
        }
        if !s.windowScreenName.isEmpty,
           let byName = NSScreen.screens.first(where: { $0.localizedName == s.windowScreenName }) {
            return byName
        }
        return nil
    }

    private func screenContaining(_ point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.contains(point) }
    }

    private func nearestScreen(to point: CGPoint) -> NSScreen? {
        NSScreen.screens.min(by: { distanceSq(point, $0.visibleFrame) < distanceSq(point, $1.visibleFrame) })
    }

    private func distanceSq(_ point: CGPoint, _ rect: NSRect) -> CGFloat {
        let cx = max(rect.minX, min(point.x, rect.maxX))
        let cy = max(rect.minY, min(point.y, rect.maxY))
        let dx = point.x - cx
        let dy = point.y - cy
        return dx * dx + dy * dy
    }

    static func displayID(of screen: NSScreen) -> Int {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0
    }

    func moveToPreset(_ preset: ClockSettings.PositionPreset, save: Bool = true) {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        hideBar()
        let f = screen.visibleFrame
        let w = window.frame.width
        let h = window.frame.height
        let p: CGFloat = 20
        let origin: NSPoint
        switch preset {
        case .topCenter:   origin = NSPoint(x: f.midX - w/2, y: f.maxY - h)
        case .rightCenter: origin = NSPoint(x: f.maxX - w, y: f.midY - h/2)
        case .topLeft:     origin = NSPoint(x: f.minX + p, y: f.maxY - h - p)
        case .topRight:    origin = NSPoint(x: f.maxX - w - p, y: f.maxY - h - p)
        case .bottomLeft:  origin = NSPoint(x: f.minX + p, y: f.minY + p)
        case .bottomRight: origin = NSPoint(x: f.maxX - w - p, y: f.minY + p)
        case .center:      origin = NSPoint(x: f.midX - w/2, y: f.midY - h/2)
        case .reset:       origin = NSPoint(x: f.maxX - w - p, y: f.maxY - h - p)
        }
        suppressPositionSaves()
        window.setFrameOrigin(origin)
        if save { savePosition(force: true) }
    }

    func moveToNextScreen() {
        guard let window else { return }
        hideBar()
        let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
        guard screens.count > 1 else { return }
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let current = screenContaining(center) ?? window.screen,
              let index = screens.firstIndex(where: { Self.displayID(of: $0) == Self.displayID(of: current) })
        else { return }
        let target = screens[(index + 1) % screens.count]
        let cf = current.visibleFrame
        let tf = target.visibleFrame
        let spanX = max(1, cf.width - window.frame.width)
        let spanY = max(1, cf.height - window.frame.height)
        let relX = min(max((window.frame.minX - cf.minX) / spanX, 0), 1)
        let relY = min(max((window.frame.minY - cf.minY) / spanY, 0), 1)
        let origin = NSPoint(x: tf.minX + relX * max(0, tf.width - window.frame.width),
                             y: tf.minY + relY * max(0, tf.height - window.frame.height))
        suppressPositionSaves()
        window.setFrameOrigin(origin)
        savePosition(force: true)
        PositionLog.write("manual screen switch -> \(target.localizedName)")
    }

    // MARK: - Sleep / wake

    @objc private func handleWillSleep(_ notification: Notification) {
        if !pendingSavedScreenRestore { savePosition() }
    }

    @objc private func handleDidWake(_ notification: Notification) {
        restoreAfterDisplayChange()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            ClockSettings.shared.refreshWorkSessionStartIfNeeded(requireAwakeDisplay: true)
        }
    }

    @objc private func handleScreensDidWake(_ notification: Notification) {
        ClockSettings.shared.refreshWorkSessionStartIfNeeded()
        restoreAfterDisplayChange()
    }

    @objc private func handleScreenParametersChanged(_ notification: Notification) {
        restoreAfterDisplayChange()
    }

    @objc private func handleAppResignActive(_ notification: Notification) {
        // Losing focus dismisses our popovers; their bindings may stay stale.
        hideBar()
        V2UIState.shared.clearPopovers()
    }

    private func restoreAfterDisplayChange() {
        guard restoresSavedPosition else { return }
        hideBar()
        V2UIState.shared.clearPopovers()
        if s.windowScreenID != 0 || !s.windowScreenName.isEmpty {
            beginSavedScreenRestore()
        } else {
            _ = restoreSavedWindowPositionIfPossible()
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        hideBar()
        V2UIState.shared.clearPopovers()
        guard NSEvent.pressedMouseButtons != 0 else {
            if !isRestoringPosition { savePosition() }
            return
        }
        ignoreSystemPositionSaves = false
        finishSavedScreenRestore()
        savePosition(force: true)
    }

    func windowDidResize(_ notification: Notification) {
        hideBar()
        V2UIState.shared.clearPopovers()
    }
}

// MARK: - Position log

enum PositionLog {
    private static let maxBytes = 48_000

    private static let url: URL = {
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("FloatingClockOverlay-position.log")
    }()

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date()))  \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxBytes {
            try? data.write(to: url)
        } else if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    static func screenSummary() -> String {
        NSScreen.screens
            .map { "\($0.localizedName)#\(ClockWindowController.displayID(of: $0)) \(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))" }
            .joined(separator: " | ")
    }
}
