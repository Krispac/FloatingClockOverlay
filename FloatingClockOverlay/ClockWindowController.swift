import AppKit
import SwiftUI
import Combine

class ClockWindowController: NSWindowController, NSWindowDelegate {

    private let s = ClockSettings.shared
    private var cancellables = Set<AnyCancellable>()
    private var savedFrameBeforeFullscreen: NSRect?
    private var burnInTimer: Timer?
    private var burnInDirection: Int = 1  // alternates drift direction
    private var dvdTimer: Timer?
    private var timerStateSink: AnyCancellable?
    private var dvdVelocity: CGPoint = CGPoint(x: 0.4, y: 0.3)
    private var dvdPosition: CGPoint = .zero
    private var isDVDBouncing = false
    private var isRestoringPosition = true
    private var pendingSavedScreenRestore = false
    private var positionRestoreTimer: Timer?
    // Set by every programmatic frame change. Cleared only by a real user drag or
    // an explicit save, so a system nudge after wake cannot become the new spot.
    private var ignoreSystemPositionSaves = false
    private var userMoveWorkItem: DispatchWorkItem?
    private var dvdLastTimestamp: TimeInterval = 0
    private var lastVisiblePanes: [OverlayPaneKind] = []
    private var isUpdatingPaneLayout = false
    private var isUserResizing = false
    private var isApplyingProgrammaticFrame = false
    private var isChangingCollapsedState = false
    private var clickThroughPanel: ClickThroughPanel?
    private let restoresSavedPosition: Bool
    private static let collapsedDiameter: CGFloat = 64
    private var previousTimerState: TimerRunState = .idle
    // The real user-facing frames. SwiftUI can briefly resize the hosting
    // window when the content switches between the orb and the full bar, so
    // never use the live frame as the anchor for a collapse/expand.
    private var stableOrbFrame: NSRect?
    private var stableFullFrame: NSRect?
    // The centre/top the bar and the orb share. Stored separately from the
    // integer window frame so a few collapse/expand cycles cannot drift.
    private var anchorX: CGFloat?
    private var anchorTop: CGFloat?

    init(restoresSavedPosition: Bool = true) {
        self.restoresSavedPosition = restoresSavedPosition
        let window = ClockWindow(
            contentRect: .zero,
            // Deliberately not resizable: macOS only offers edge tiling for
            // resizable windows, and the bar must never be caught by a
            // screen-edge hot spot.
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        configureWindow()
        setupObservers()
        setupAlwaysOnTop()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Initial Setup

    private func configureWindow() {
        guard let window = window else { return }

        window.delegate                    = self
        window.level                       = .screenSaver   // above everything
        window.isOpaque                    = false
        window.backgroundColor             = .clear
        window.hasShadow                   = false
        // canJoinAllSpaces  → visible on every Space
        // fullScreenAuxiliary → visible over full-screen apps
        // stationary        → doesn't move during Spaces animation
        window.collectionBehavior          = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isMovableByWindowBackground = true
        window.ignoresMouseEvents          = s.isClickThrough
        window.alphaValue                  = s.windowOpacity
        // Sensible drag-resize limits
        window.minSize = NSSize(width: 80,   height: 30)
        window.maxSize = NSSize(width: 3000, height: 1000)

        window.contentView = NSHostingView(rootView: ClockView())
        lastVisiblePanes = s.visiblePaneKinds

        isRestoringPosition = true
        if s.isFullScreen {
            applyFullScreen(true, animate: false)
        } else if s.isCollapsed {
            // Restore the small orb at the position saved while collapsed.
            // Sizing first matters: the saved origin belongs to the orb, not
            // to the full bar that may have been there before collapsing.
            window.minSize = NSSize(width: 40, height: 40)
            isApplyingProgrammaticFrame = true
            window.setContentSize(NSSize(width: Self.collapsedDiameter,
                                         height: Self.collapsedDiameter))
            isApplyingProgrammaticFrame = false
            restorePosition()
            clampToScreen(window)
        } else {
            applyPreset(s.sizePreset, animate: false)
            restorePosition()
        }
        isRestoringPosition = false
        captureStableFrame()
        captureAnchorFromCurrentFrame()
        previousTimerState = TimeController.shared.timerState

        if s.isVisible && (s.visiblePaneCount > 0 || s.isCollapsed) {
            window.orderFrontRegardless()
        }
        setupBurnInPrevention()
        setupDVDBounce()
        setupClickThroughPanel()
        // A launch directly into the collapsed state must still leave the orb
        // clickable when click-through is enabled. ConfigureWindow initially
        // applies the raw preference before the collapsed override exists.
        applyMousePassthrough()
    }

    // Monitors left of or below the main display have negative coordinates, so
    // "has a saved position" can't be judged by sign.
    private var hasSavedPosition: Bool { UserDefaults.standard.object(forKey: "windowX") != nil }

    private func restorePosition() {
        guard let window = window else { return }
        if restoreToSavedScreen(window, allowClamp: true) { return }

        if s.windowScreenID != 0 || !s.windowScreenName.isEmpty {
            // The saved external display is not connected yet. Show a
            // temporary fallback, but keep the saved monitor/offset intact.
            restoreFallback(window)
            beginSavedScreenRestore()
        } else {
            restoreFallback(window)
        }
    }

    private func restoreToSavedScreen(_ window: NSWindow, allowClamp: Bool = false) -> Bool {
        guard s.windowScreenID != 0 || !s.windowScreenName.isEmpty,
              let targetScreen = savedScreen()
        else { return false }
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
        if targetID != 0, s.windowScreenID != targetID {
            s.windowScreenID = targetID
        }
        captureStableFrame()
        captureAnchorFromCurrentFrame()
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
                captureStableFrame()
                captureAnchorFromCurrentFrame()
                return
            }
        }
        // Temporary spot only: saving it would overwrite the monitor we retry for.
        suppressPositionSaves()
        isRestoringPosition = true
        moveToPreset(.topRight, save: false)
        isRestoringPosition = false
        captureStableFrame()
        captureAnchorFromCurrentFrame()
    }

    private func beginSavedScreenRestore() {
        guard s.windowScreenID != 0 || !s.windowScreenName.isEmpty else { return }
        PositionLog.write("waiting for saved screen id=\(s.windowScreenID) name=\"\(s.windowScreenName)\"; connected=\(PositionLog.screenSummary())")
        pendingSavedScreenRestore = true
        positionRestoreTimer?.invalidate()
        let started = Date()
        positionRestoreTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.restoreSavedWindowPositionIfPossible() {
                self.finishSavedScreenRestore()
            } else if Date().timeIntervalSince(started) >= 60 {
                // Keep the saved position pending. A later display-change
                // notification, or a manual move, will resolve it.
                timer.invalidate()
                PositionLog.write("gave up waiting after 60s; connected=\(PositionLog.screenSummary())")
            }
        }
        if restoreSavedWindowPositionIfPossible() {
            finishSavedScreenRestore()
        }
    }

    private func finishSavedScreenRestore() {
        pendingSavedScreenRestore = false
        positionRestoreTimer?.invalidate()
        positionRestoreTimer = nil
    }

    private func cancelPendingSavedScreenRestore() {
        pendingSavedScreenRestore = false
        positionRestoreTimer?.invalidate()
        positionRestoreTimer = nil
    }

    private func suppressPositionSaves() {
        ignoreSystemPositionSaves = true
    }

    private var isPositionSaveSuppressed: Bool {
        ignoreSystemPositionSaves
    }

    // A real drag starts with windowWillMove; keeping that signal (plus the
    // pressed-button check) means a manual move is never mistaken for a
    // system reflow after wake.
    private func noteUserMove() {
        userMoveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.userMoveWorkItem = nil }
        userMoveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private var isUserMovingWindow: Bool {
        userMoveWorkItem != nil || NSEvent.pressedMouseButtons != 0
    }

    // MARK: - Always On Top (across every app switch)

    private func setupAlwaysOnTop() {
        // Every time the user switches to any app, push the clock back to front.
        // The .screenSaver level already beats normal windows; this call handles
        // edge cases (full-screen games, presentation tools, etc.).
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(bringToFront),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        if restoresSavedPosition {
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleWillSleep),
                name: NSWorkspace.willSleepNotification,
                object: nil
            )
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleDidWake),
                name: NSWorkspace.didWakeNotification,
                object: nil
            )
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleScreensDidWake),
                name: NSWorkspace.screensDidWakeNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleScreenParametersChanged),
                name: NSApplication.didChangeScreenParametersNotification,
                object: nil
            )
        }
    }

    @objc private func bringToFront() {
        guard s.isVisible, s.visiblePaneCount > 0 || s.isCollapsed else { return }
        // Small delay so the newly activated app finishes raising its own windows first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            // orderFrontRegardless bypasses the normal "active app" restriction.
            self?.window?.orderFrontRegardless()
        }
    }

    @objc private func handleWillSleep(_ notification: Notification) {
        if !pendingSavedScreenRestore { savePosition() }
    }

    @objc private func handleDidWake(_ notification: Notification) {
        restoreAfterDisplayChange()
        // Fallback for wake paths where screensDidWake is delayed or absent.
        // The display check keeps a DarkWake from starting the work session.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            ClockSettings.shared.refreshWorkSessionStartIfNeeded(requireAwakeDisplay: true)
        }
    }

    // A full display wake is the point where the user can actually start
    // working. DarkWake does not post this notification, so maintenance wakes
    // cannot move the work-time start earlier.
    @objc private func handleScreensDidWake(_ notification: Notification) {
        ClockSettings.shared.refreshWorkSessionStartIfNeeded()
        restoreAfterDisplayChange()
    }

    @objc private func handleScreenParametersChanged(_ notification: Notification) {
        restoreAfterDisplayChange()
    }

    // macOS can reflow borderless windows when displays go to sleep or the
    // monitor layout changes. Reapply the last user position after the display
    // stack has settled, using the saved screen-relative coordinates.
    private func restoreAfterDisplayChange() {
        guard restoresSavedPosition else { return }
        PositionLog.write("display change; connected=\(PositionLog.screenSummary())")
        if s.windowScreenID != 0 || !s.windowScreenName.isEmpty {
            beginSavedScreenRestore()
        } else {
            _ = restoreSavedWindowPositionIfPossible()
        }
    }

    @discardableResult
    private func restoreSavedWindowPositionIfPossible() -> Bool {
        guard let window = window, !s.isFullScreen else { return true }
        if restoreToSavedScreen(window, allowClamp: true) { return true }

        // Wait for a saved external display instead of overwriting its
        // position with the screen that macOS temporarily reflowed us onto.
        guard s.windowScreenID == 0 && s.windowScreenName.isEmpty else { return false }

        let savedFrame = NSRect(
            origin: NSPoint(x: s.windowX, y: s.windowY),
            size: window.frame.size
        )
        if hasSavedPosition,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(savedFrame) }) {
            suppressPositionSaves()
            isRestoringPosition = true
            window.setFrameOrigin(savedFrame.origin)
            isRestoringPosition = false
            captureStableFrame()
            captureAnchorFromCurrentFrame()
            return true
        }

        suppressPositionSaves()
        isRestoringPosition = true
        clampToScreen(window)
        isRestoringPosition = false
        captureStableFrame()
        captureAnchorFromCurrentFrame()
        return true
    }

    // MARK: - Observers

    private func setupObservers() {
        NotificationCenter.default
            .publisher(for: .userDragBegan)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, !self.isDVDBouncing else { return }
                self.ignoreSystemPositionSaves = false
                self.noteUserMove()
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .switchScreen)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.moveToNextScreen() }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .userInteraction)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.ignoreSystemPositionSaves = false }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .suppressPositionSaves)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.suppressPositionSaves() }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .toggleClickThrough)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.s.isClickThrough.toggle() }
            .store(in: &cancellables)

        s.$isClickThrough
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ct in
                // .resizable stays in the mask always — mouse events are what
                // control whether the user can interact (drag/resize).
                self?.applyMousePassthrough()
            }
            .store(in: &cancellables)

        timerStateSink = TimeController.shared.$timerState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.applyMousePassthrough()
                self.handleTimerStateChange(state)
            }

        s.$windowOpacity
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.window?.alphaValue = $0 }
            .store(in: &cancellables)

        s.$isVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                guard let self = self else { return }
                if visible && (self.s.visiblePaneCount > 0 || self.s.isCollapsed) {
                    self.window?.orderFrontRegardless()
                } else {
                    self.window?.orderOut(nil)
                }
                self.updateClickThroughPanel()
            }
            .store(in: &cancellables)

        s.$isCollapsed
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] collapsed in
                self?.applyCollapsedState(collapsed, animated: true)
            }
            .store(in: &cancellables)

        Publishers.MergeMany(
            s.$showPrimaryPane.map   { _ in () }.eraseToAnyPublisher(),
            s.$showClockCompanion.map { _ in () }.eraseToAnyPublisher(),
            s.$showWorkTimePane.map   { _ in () }.eraseToAnyPublisher(),
            s.$overlayMode.map       { _ in () }.eraseToAnyPublisher(),
            s.$verticalLayout.map    { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.updatePaneLayout() }
        .store(in: &cancellables)

        s.$isFullScreen
            .receive(on: DispatchQueue.main)
            .sink { [weak self] fs in
                guard let self else { return }
                if fs && self.s.isCollapsed {
                    // A full-screen transparent window with only an orb in it
                    // would swallow clicks. Wake the bar first, then fill.
                    self.suppressPositionSaves()
                    self.s.isCollapsed = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
                        self.applyFullScreen(fs, animate: true)
                    }
                } else {
                    self.applyFullScreen(fs, animate: true)
                }
            }
            .store(in: &cancellables)

        s.$sizePreset
            .receive(on: DispatchQueue.main)
            .sink { [weak self] preset in
                guard let self = self, !self.s.isFullScreen else { return }
                self.applyPreset(preset, animate: false)
            }
            .store(in: &cancellables)

        Publishers.MergeMany(
            s.$fontSize.map    { _ in () }.eraseToAnyPublisher(),
            s.$showSeconds.map { _ in () }.eraseToAnyPublisher(),
            s.$use24Hour.map   { _ in () }.eraseToAnyPublisher(),
            s.$showAmPm.map    { _ in () }.eraseToAnyPublisher(),
            s.$fontFamily.map  { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
        .sink { [weak self] in
            guard let self = self,
                  !self.s.isFullScreen,
                  self.s.sizePreset != .custom else { return }
            self.applyPreset(self.s.sizePreset, animate: false)
        }
        .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self, selector: #selector(handlePositionPreset(_:)),
            name: .moveToPreset, object: nil
        )
    }

    // MARK: - Full Screen

    func applyFullScreen(_ enable: Bool, animate: Bool) {
        guard let window = window, let screen = NSScreen.main else { return }
        if enable {
            if savedFrameBeforeFullscreen == nil {
                savedFrameBeforeFullscreen = window.frame
            }
            isApplyingProgrammaticFrame = true
            window.setFrame(screen.frame, display: true, animate: animate)
            isApplyingProgrammaticFrame = false
        } else {
            if let saved = savedFrameBeforeFullscreen {
                isApplyingProgrammaticFrame = true
                window.setFrame(saved, display: true, animate: animate)
                isApplyingProgrammaticFrame = false
                savedFrameBeforeFullscreen = nil
            } else {
                applyPreset(s.sizePreset, animate: animate)
            }
        }
        updateClickThroughPanel()
    }

    // MARK: - Size Presets

    func applyPreset(_ preset: SizePreset, animate: Bool) {
        guard let window = window, !s.isCollapsed else { return }

        if preset == .fullScreen {
            s.isFullScreen = true
            return
        }

        let paneSize: NSSize
        if preset == .custom {
            paneSize = NSSize(width: s.customWidth, height: s.customHeight)
        } else if let ps = preset.contentSize {
            paneSize = ps
        } else {
            return
        }

        let count = max(1, s.visiblePaneCount)
        let size = layoutSize(paneSize, count: count)
        isApplyingProgrammaticFrame = true
        window.setContentSize(size)
        isApplyingProgrammaticFrame = false
        if !isRestoringPosition {
            let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
            if let screen = screenContaining(center) ?? nearestScreen(to: center) ?? NSScreen.main {
                var frame = window.frame
                frame.origin.x = min(frame.origin.x, screen.visibleFrame.maxX - frame.width)
                frame.origin.y = min(frame.origin.y, screen.visibleFrame.maxY - frame.height)
                frame.origin.x = max(frame.origin.x, screen.visibleFrame.minX)
                frame.origin.y = max(frame.origin.y, screen.visibleFrame.minY)
                window.setFrameOrigin(frame.origin)
            }
        }
        captureStableFrame()
        captureAnchorFromCurrentFrame()
    }

    // MARK: - Pane Layout

    private var paneSize: NSSize {
        if s.sizePreset == .custom {
            return NSSize(width: s.customWidth, height: s.customHeight)
        }
        if let ps = s.sizePreset.contentSize {
            return ps
        }
        return NSSize(width: s.customWidth, height: s.customHeight)
    }

    private func layoutSize(_ pane: NSSize, count: Int) -> NSSize {
        let n = CGFloat(max(1, count))
        if s.verticalLayout {
            let vp = verticalPaneSize(pane)
            return NSSize(width: vp.width, height: vp.height * n)
        }
        return NSSize(width: pane.width * n, height: pane.height)
    }

    // A vertical pane only has to hold two or three stacked numbers, so it is
    // narrower and much shorter than the horizontal pane it comes from.
    private func verticalPaneSize(_ pane: NSSize) -> NSSize {
        NSSize(width: (pane.height * 0.8).rounded(),
               height: (pane.height * 2.45).rounded())
    }

    private func updatePaneLayout() {
        guard let window = window, !s.isFullScreen else { return }

        let newPanes = s.visiblePaneKinds
        let count = newPanes.count

        // Changing panes or orientation in Settings must not yank the user out
        // of the resting orb. The full frame is rebuilt when they expand.
        // Keep the orb present even with zero panes: it is the way back.
        if s.isCollapsed {
            lastVisiblePanes = newPanes
            if s.isVisible { window.orderFrontRegardless() }
            updateClickThroughPanel()
            return
        }

        if count == 0 {
            lastVisiblePanes = []
            window.orderOut(nil)
            return
        }

        let pane = paneSize
        let newSize = layoutSize(pane, count: count)
        let oldFrame = window.frame
        var origin = oldFrame.origin
        let wasVertical = oldFrame.height > oldFrame.width

        // Keep a surviving pane at its exact screen position when panes are
        // added or removed. The first shared pane is the reference; if a new
        // pane appears on the left, that shifts the window left instead.
        if wasVertical != s.verticalLayout {
            // Orientation switch: keep the bar's horizontal centre and grow
            // downwards from its top edge.
            origin.x = oldFrame.midX - newSize.width / 2
            origin.y = oldFrame.maxY - newSize.height
        } else if !lastVisiblePanes.isEmpty {
            let shared = newPanes.first { lastVisiblePanes.contains($0) }
                ?? lastVisiblePanes.first { newPanes.contains($0) }
            if let shared,
               let oldIndex = lastVisiblePanes.firstIndex(of: shared),
               let newIndex = newPanes.firstIndex(of: shared) {
                if s.verticalLayout {
                    let vp = verticalPaneSize(pane)
                    let oldPaneHeight = oldFrame.height / CGFloat(max(1, lastVisiblePanes.count))
                    let sharedTop = oldFrame.maxY - CGFloat(oldIndex) * oldPaneHeight
                    origin.y = sharedTop - CGFloat(newIndex + 1) * vp.height
                } else {
                    let oldPaneWidth = oldFrame.width / CGFloat(max(1, lastVisiblePanes.count))
                    let sharedX = oldFrame.origin.x + CGFloat(oldIndex) * oldPaneWidth
                    origin.x = sharedX - CGFloat(newIndex) * pane.width
                }
            }
        }

        isUpdatingPaneLayout = true
        // The vertical strip is narrower than the horizontal minimum.
        window.minSize = s.verticalLayout
            ? NSSize(width: 56, height: 120)
            : NSSize(width: 80, height: 30)
        window.setFrame(NSRect(origin: origin, size: newSize),
                        display: true)
        isUpdatingPaneLayout = false

        clampToScreen(window)
        lastVisiblePanes = newPanes

        if s.isVisible { window.orderFrontRegardless() }
        savePosition()
        captureStableFrame()
        captureAnchorFromCurrentFrame()
        updateClickThroughPanel()
    }

    // MARK: - Collapse / Expand

    private func handleTimerStateChange(_ state: TimerRunState) {
        let previous = previousTimerState
        previousTimerState = state
        guard s.isCollapsed, state != previous else { return }
        // Wake for the red "finish what you are doing" window as well as the
        // break itself. The 15-minute grace period must never happen invisibly.
        if state == .finished || state == .breakRunning {
            suppressPositionSaves()
            s.isCollapsed = false
        }
    }

    private func applyCollapsedState(_ collapsed: Bool, animated: Bool) {
        guard let window = window, !s.isFullScreen else { return }
        applyMousePassthrough()

        if !collapsed && s.visiblePaneCount == 0 {
            s.showPrimaryPane = true
        }

        let referenceFrame = (collapsed ? stableFullFrame : stableOrbFrame) ?? window.frame
        let anchor = CGPoint(x: anchorX ?? referenceFrame.midX,
                             y: anchorTop ?? referenceFrame.maxY)
        let intendedAnchor = anchor
        let screen = screenContaining(CGPoint(x: anchor.x, y: anchor.y - 1))
            ?? window.screen ?? NSScreen.main

        let target: NSRect
        if collapsed {
            let size = NSSize(width: Self.collapsedDiameter,
                              height: Self.collapsedDiameter)
            // Keep the orb's top edge and horizontal centre where the bar's
            // were. Expanding later reconstructs the exact same bar frame.
            let origin = NSPoint(x: anchor.x - size.width / 2,
                                 y: anchor.y - size.height)
            target = integralOrigin(clampedFrame(NSRect(origin: origin, size: size),
                                                 on: screen))
            window.minSize = NSSize(width: 40, height: 40)
        } else {
            let size = layoutSize(paneSize, count: max(1, s.visiblePaneCount))
            let origin = NSPoint(x: anchor.x - size.width / 2,
                                 y: anchor.y - size.height)
            target = integralOrigin(clampedFrame(NSRect(origin: origin, size: size),
                                                 on: screen))
            window.minSize = s.verticalLayout
                ? NSSize(width: 56, height: 120)
                : NSSize(width: 80, height: 30)
        }
        PositionLog.write("\(collapsed ? "collapse" : "expand") reference=\(Int(referenceFrame.width))x\(Int(referenceFrame.height))@\(Int(referenceFrame.minX)),\(Int(referenceFrame.minY)) custom=\(Int(s.customWidth))x\(Int(s.customHeight)) panes=\(s.visiblePaneCount) vertical=\(s.verticalLayout) target=\(Int(target.width))x\(Int(target.height))@\(Int(target.minX)),\(Int(target.minY))")

        guard target != window.frame else {
            updateClickThroughPanel()
            return
        }

        isApplyingProgrammaticFrame = true
        isChangingCollapsedState = true
        suppressPositionSaves()
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = collapsed ? 0.28 : 0.38
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(target, display: true)
            } completionHandler: { [weak self] in
                guard let self else { return }
                self.isApplyingProgrammaticFrame = false
                self.isUserResizing = false
                self.savePosition(force: true)
                self.anchorX = intendedAnchor.x
                self.anchorTop = intendedAnchor.y
                self.updateClickThroughPanel()
                self.applyMousePassthrough()
                // The live-resize notifications can arrive just after the
                // animation completion. Keep the size guard up until they do.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
                    self?.isChangingCollapsedState = false
                }
            }
        } else {
            window.setFrame(target, display: true)
            isApplyingProgrammaticFrame = false
            isUserResizing = false
            savePosition(force: true)
            anchorX = intendedAnchor.x
            anchorTop = intendedAnchor.y
            updateClickThroughPanel()
            applyMousePassthrough()
            isChangingCollapsedState = false
        }
    }

    private func clampedFrame(_ frame: NSRect, on screen: NSScreen?) -> NSRect {
        guard let screen else { return frame }
        let vf = screen.visibleFrame
        var result = frame
        result.origin.x = clamp(result.origin.x,
                                low: vf.minX,
                                high: max(vf.minX, vf.maxX - result.width))
        result.origin.y = clamp(result.origin.y,
                                low: vf.minY,
                                high: max(vf.minY, vf.maxY - result.height))
        return result
    }

    private func clamp(_ value: CGFloat, low: CGFloat, high: CGFloat) -> CGFloat {
        min(max(value, low), high)
    }

    // AppKit otherwise rounds a fractional origin against the width and the
    // bar grows by a pixel on every collapse/expand cycle.
    private func integralOrigin(_ frame: NSRect) -> NSRect {
        var result = frame
        result.origin.x = floor(result.origin.x)
        result.origin.y = floor(result.origin.y)
        return result
    }

    private func captureStableFrame() {
        guard let window = window else { return }
        if s.isCollapsed {
            stableOrbFrame = window.frame
        } else {
            stableFullFrame = window.frame
        }
    }

    func refreshStableFrame() {
        captureStableFrame()
        captureAnchorFromCurrentFrame()
    }

    private func captureAnchorFromCurrentFrame() {
        guard let window = window else { return }
        let frame = (s.isCollapsed ? stableOrbFrame : stableFullFrame) ?? window.frame
        anchorX = frame.midX
        anchorTop = frame.maxY
    }

    private func clampToScreen(_ window: NSWindow) {
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let screen = screenContaining(center) ?? nearestScreen(to: center) else { return }
        let vf = screen.visibleFrame
        var frame = window.frame
        frame.origin.x = min(max(frame.origin.x, vf.minX), vf.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, vf.minY), vf.maxY - frame.height)
        suppressPositionSaves()
        window.setFrameOrigin(frame.origin)
    }

    // MARK: - Position Presets

    @objc private func handlePositionPreset(_ note: Notification) {
        guard let preset = note.object as? ClockSettings.PositionPreset else { return }
        if s.isCollapsed {
            suppressPositionSaves()
            s.isCollapsed = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self] in
                self?.moveToPreset(preset)
            }
        } else {
            moveToPreset(preset)
        }
    }

    func moveToPreset(_ preset: ClockSettings.PositionPreset, save: Bool = true) {
        guard let window = window, let screen = window.screen ?? NSScreen.main else { return }
        let f = screen.visibleFrame
        let w = window.frame.width
        let h = window.frame.height
        let p: CGFloat = 20

        let origin: NSPoint
        switch preset {
        case .topCenter:   origin = NSPoint(x: f.midX - w/2,   y: f.maxY - h)
        case .rightCenter: origin = NSPoint(x: f.maxX - w,     y: f.midY - h/2)
        case .topLeft:     origin = NSPoint(x: f.minX + p,     y: f.maxY - h - p)
        case .topRight:    origin = NSPoint(x: f.maxX - w - p, y: f.maxY - h - p)
        case .bottomLeft:  origin = NSPoint(x: f.minX + p,     y: f.minY + p)
        case .bottomRight: origin = NSPoint(x: f.maxX - w - p, y: f.minY + p)
        case .center:      origin = NSPoint(x: f.midX - w/2,   y: f.midY - h/2)
        case .reset:       origin = NSPoint(x: f.maxX - w - p, y: f.maxY - h - p)
        }

        if save {
            cancelPendingSavedScreenRestore()
            suppressPositionSaves()
        } else {
            suppressPositionSaves()
        }
        window.setFrameOrigin(origin)
        if save { savePosition(force: true) }
    }

    // Cycles the clock through the connected displays, keeping the same relative
    // spot (top-centre stays top-centre). Manual, deterministic escape hatch for
    // the cases where a wake does not restore the saved display by itself.
    func moveToNextScreen() {
        guard let window = window, !s.isFullScreen else { return }
        let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
        guard screens.count > 1 else { return }

        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let current = screenContaining(center) ?? window.screen,
              let index = screens.firstIndex(where: { Self.displayID(of: $0) == Self.displayID(of: current) })
        else { return }
        let target = screens[(index + 1) % screens.count]

        let origin = relativeOrigin(of: window, from: current, to: target)
        cancelPendingSavedScreenRestore()
        suppressPositionSaves()
        window.setFrameOrigin(origin)
        savePosition(force: true)
        PositionLog.write("manual screen switch -> \(target.localizedName) origin=\(Int(origin.x)),\(Int(origin.y))")
    }

    private func relativeOrigin(of window: NSWindow, from current: NSScreen, to target: NSScreen) -> NSPoint {
        let cf = current.visibleFrame
        let tf = target.visibleFrame
        let w = window.frame.width
        let h = window.frame.height

        let spanX = max(1, cf.width - w)
        let spanY = max(1, cf.height - h)
        let relX = min(max((window.frame.minX - cf.minX) / spanX, 0), 1)
        let relY = min(max((window.frame.minY - cf.minY) / spanY, 0), 1)

        return NSPoint(x: tf.minX + relX * max(0, tf.width - w),
                       y: tf.minY + relY * max(0, tf.height - h))
    }

    // MARK: - Burn-in Prevention

    private func setupBurnInPrevention() {
        s.$burnInPrevention
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                if enabled {
                    self?.startBurnInTimer()
                } else {
                    self?.burnInTimer?.invalidate()
                    self?.burnInTimer = nil
                }
            }
            .store(in: &cancellables)

        s.$burnInInterval
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, self.s.burnInPrevention else { return }
                self.startBurnInTimer()
            }
            .store(in: &cancellables)
    }

    // Click-through normally makes the overlay transparent to the mouse. When
    // the timer reaches zero or a break runs, keep the overlay clickable so the
    // user can acknowledge the alert or end the break with a single click. The
    // user's Click-Through preference is not changed.
    private func applyMousePassthrough() {
        guard let window = window else { return }
        // The orb is the way back. It must stay clickable even when the full
        // overlay is in click-through mode.
        if s.isCollapsed {
            window.ignoresMouseEvents = false
            return
        }
        let tc = TimeController.shared
        let interactionRequired = tc.timerState == .finished || tc.isOnBreak
        window.ignoresMouseEvents = s.isClickThrough && !interactionRequired
    }

    // MARK: - Click-Through Button

    private func setupClickThroughPanel() {
        guard clickThroughPanel == nil, let window = window else { return }
        let panel = ClickThroughPanel()
        clickThroughPanel = panel
        window.addChildWindow(panel, ordered: .above)
        updateClickThroughPanel()
    }

    private func updateClickThroughPanel() {
        guard let window = window, let panel = clickThroughPanel else { return }
        let shouldShow = s.isVisible && !s.isFullScreen && !s.isCollapsed
            && s.visiblePaneCount > 0 && window.isVisible
        guard shouldShow else {
            panel.orderOut(nil)
            return
        }
        let size = panel.frame.size
        // Keep the eye inside the card in both layouts. In the vertical strip
        // it shares the bottom edge with the screen switch, so it must not be
        // placed below the window.
        let inset: CGFloat = 4
        let origin = NSPoint(x: window.frame.maxX - size.width - inset,
                             y: window.frame.minY + inset)
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    private func startBurnInTimer() {
        burnInTimer?.invalidate()
        let interval = max(30, s.burnInInterval)
        burnInTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.driftPosition()
        }
    }

    private func driftPosition() {
        guard let window = window, !s.isFullScreen, let screen = NSScreen.main else { return }
        let drift: CGFloat = 4
        burnInDirection *= -1
        let dx = CGFloat(burnInDirection) * drift
        let dy = CGFloat(burnInDirection) * drift

        var origin = window.frame.origin
        origin.x += dx
        origin.y += dy

        let vf = screen.visibleFrame
        origin.x = min(max(origin.x, vf.minX), vf.maxX - window.frame.width)
        origin.y = min(max(origin.y, vf.minY), vf.maxY - window.frame.height)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 1.5
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrameOrigin(origin)
        }
        savePosition()
    }

    // MARK: - DVD Bounce

    private func setupDVDBounce() {
        s.$dvdBounce
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                if enabled {
                    self?.startDVDBounce()
                } else {
                    self?.stopDVDBounce()
                }
            }
            .store(in: &cancellables)

        s.$dvdBounceSpeed
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] speed in
                guard let self = self, self.s.dvdBounce else { return }
                let len = sqrt(self.dvdVelocity.x * self.dvdVelocity.x + self.dvdVelocity.y * self.dvdVelocity.y)
                if len > 0 {
                    self.dvdVelocity.x = self.dvdVelocity.x / len * speed
                    self.dvdVelocity.y = self.dvdVelocity.y / len * speed
                }
            }
            .store(in: &cancellables)
    }

    private func startDVDBounce() {
        stopDVDBounce(returnHome: false)
        guard let window = window else { return }
        savePosition()
        isDVDBouncing = true
        dvdPosition = CGPoint(x: window.frame.origin.x, y: window.frame.origin.y)
        let speed = s.dvdBounceSpeed
        let angle = Double.random(in: 0.3...1.2)
        dvdVelocity = CGPoint(x: speed * cos(angle), y: speed * sin(angle))
        dvdLastTimestamp = 0

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.dvdTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        dvdTimer = timer
    }

    private func stopDVDBounce(returnHome: Bool = true) {
        let wasBouncing = isDVDBouncing
        dvdTimer?.invalidate()
        dvdTimer = nil
        isDVDBouncing = false
        // Glide back to where the clock sat before bouncing began.
        guard returnHome, wasBouncing, let window = window, !s.isFullScreen,
              hasSavedPosition else { return }
        let home = NSRect(origin: NSPoint(x: s.windowX, y: s.windowY), size: window.frame.size)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.45
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(home, display: true)
        }
    }

    private func dvdTick() {
        guard let window = window, !s.isFullScreen else { return }
        let now = CACurrentMediaTime()
        let dt: CGFloat
        if dvdLastTimestamp > 0 {
            dt = min(CGFloat(now - dvdLastTimestamp), 0.05) * 60.0
        } else {
            dt = 1.0
        }
        dvdLastTimestamp = now

        let w = window.frame.width
        let h = window.frame.height

        var newX = dvdPosition.x + dvdVelocity.x * dt
        var newY = dvdPosition.y + dvdVelocity.y * dt

        let clockRect = NSRect(x: newX, y: newY, width: w, height: h)

        // Find which screen the clock center is on (or nearest)
        let center = CGPoint(x: clockRect.midX, y: clockRect.midY)
        let currentScreen = screenContaining(center) ?? nearestScreen(to: center)
        guard let screen = currentScreen else { return }
        let vf = screen.visibleFrame

        // Bounce off edges of the current screen
        if newX < vf.minX {
            newX = vf.minX
            dvdVelocity.x = abs(dvdVelocity.x)
        } else if newX + w > vf.maxX {
            // Allow crossing to an adjacent screen
            let nextCenter = CGPoint(x: newX + w / 2, y: center.y)
            if let nextScreen = screenContaining(nextCenter), nextScreen != screen {
                // Moving onto another screen — don't bounce
            } else {
                newX = vf.maxX - w
                dvdVelocity.x = -abs(dvdVelocity.x)
            }
        }

        if newX < vf.minX {
            let nextCenter = CGPoint(x: newX + w / 2, y: center.y)
            if let nextScreen = screenContaining(nextCenter), nextScreen != screen {
                // Moving onto another screen — don't bounce
            } else {
                newX = vf.minX
                dvdVelocity.x = abs(dvdVelocity.x)
            }
        }

        if newY < vf.minY {
            newY = vf.minY
            dvdVelocity.y = abs(dvdVelocity.y)
        } else if newY + h > vf.maxY {
            newY = vf.maxY - h
            dvdVelocity.y = -abs(dvdVelocity.y)
        }

        // Safety: clamp to nearest screen so the clock never lands in a dead zone
        let finalCenter = CGPoint(x: newX + w / 2, y: newY + h / 2)
        if screenContaining(finalCenter) == nil {
            if let nearest = nearestScreen(to: finalCenter) {
                let sf = nearest.visibleFrame
                newX = min(max(newX, sf.minX), sf.maxX - w)
                newY = min(max(newY, sf.minY), sf.maxY - h)
            }
        }

        dvdPosition = CGPoint(x: newX, y: newY)
        window.setFrameOrigin(dvdPosition)
        if s.isCollapsed {
            captureStableFrame()
            captureAnchorFromCurrentFrame()
        }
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

    // MARK: - Screen Identity

    // macOS can rename a display when it reconnects after a wake ("LG ULTRAWIDE"
    // may come back with a suffix). The hardware ID survives that, so it is the
    // primary key; the name stays as a fallback for older saved state.
    static func displayID(of screen: NSScreen) -> Int {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0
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

    // MARK: - Persistence

    func savePosition(force: Bool = false) {
        // While bouncing, keep the pre-bounce spot as the saved position.
        guard let window = window, !isDVDBouncing else { return }
        // A display change can temporarily reflow the window onto another
        // screen. Do not persist that transient frame unless the user is
        // actively dragging or explicitly saving a new position.
        if !force && (pendingSavedScreenRestore || ignoreSystemPositionSaves) { return }
        let origin = window.frame.origin
        s.windowX = origin.x
        s.windowY = origin.y

        // Save position relative to the screen the clock is on
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        if let screen = screenContaining(center) ?? nearestScreen(to: center) {
            let sf = screen.frame
            let id = Self.displayID(of: screen)
            if id != s.windowScreenID || screen.localizedName != s.windowScreenName {
                PositionLog.write("saved screen changed: \(screen.localizedName) id=\(id)")
            }
            s.windowScreenID      = id
            s.windowScreenOffsetX = origin.x - sf.origin.x
            s.windowScreenOffsetY = origin.y - sf.origin.y
            s.windowScreenName = screen.localizedName
        }
        captureStableFrame()
        captureAnchorFromCurrentFrame()
        UserDefaults.standard.synchronize()
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        updateClickThroughPanel()
        // Only a real drag of the window edge may change the saved pane size.
        // Programmatic layout changes (pane toggles, vertical switch, wake
        // reflow) must never leak their intermediate frames into the settings.
        guard isUserResizing, !s.isFullScreen,
              !isUpdatingPaneLayout, !isApplyingProgrammaticFrame,
              !isChangingCollapsedState, !s.isCollapsed else { return }
        persistPaneSize()
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard !isApplyingProgrammaticFrame, !isChangingCollapsedState else { return }
        isUserResizing = true
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        isUserResizing = false
        guard !s.isFullScreen, !s.isCollapsed,
              !isApplyingProgrammaticFrame, !isChangingCollapsedState else { return }
        persistPaneSize()
    }

    private func persistPaneSize() {
        guard let window = window, !s.isCollapsed else { return }
        let paneCount = CGFloat(max(1, s.visiblePaneCount))
        if s.verticalLayout {
            // Vertical swaps the role of the two pane dimensions.
            s.customWidth  = Double(window.frame.height / paneCount)
            s.customHeight = Double(window.frame.width / 0.8)
        } else {
            s.customWidth  = Double(window.frame.width / paneCount)
            s.customHeight = Double(window.frame.height)
        }
        if s.sizePreset != .custom { s.sizePreset = .custom }
        captureStableFrame()
        captureAnchorFromCurrentFrame()
    }

    func windowDidMove(_ notification: Notification) {
        updateClickThroughPanel()
        guard !isDVDBouncing else { return }
        if isUserMovingWindow {
            ignoreSystemPositionSaves = false
            noteUserMove()
            cancelPendingSavedScreenRestore()
            savePosition(force: true)
            return
        }
        guard !isRestoringPosition, !isPositionSaveSuppressed, !pendingSavedScreenRestore else { return }
        savePosition()
    }

}

// Small rolling log for display/position decisions. A wake with a late external
// display is hard to reproduce, so the next occurrence leaves evidence instead
// of guesswork. Capped, plain text, no user content.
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

// MARK: - Custom Window (easier dragging)

class ClockWindow: NSWindow {
    private var pendingSingleClick: DispatchWorkItem?
    private var orbDragStartOrigin: NSPoint?
    private var orbDragStartMouse: NSPoint?
    private var orbDragMoved = false
    private let controlSize: CGFloat = 16
    private let controlInset: CGFloat = 8
    private let controlHitPadding: CGFloat = 4

    private struct PaneHitArea {
        let frame: NSRect
        let kind: OverlayPaneKind
    }

    override func mouseDown(with event: NSEvent) {
        let loc = event.locationInWindow
        let pane = paneHitArea(at: loc)
        NotificationCenter.default.post(name: .userInteraction, object: nil)

        if ClockSettings.shared.isCollapsed {
            // Track the gesture ourselves. performDrag can return before
            // AppKit commits the frame origin, which made every click look
            // like a drag and every drag look like a click.
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
            orbDragStartOrigin = frame.origin
            orbDragStartMouse = NSEvent.mouseLocation
            orbDragMoved = false
            return
        }

        if NSScreen.screens.count > 1, screenSwitchRect.contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                NotificationCenter.default.post(name: .switchScreen, object: nil)
            }
            return
        }

        if let pane = pane, closeRect(for: pane).contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                closePane(pane)
            }
            return
        }

        if let pane = pane,
           ClockSettings.shared.visiblePaneCount > 1,
           pane.kind == centerControlPane,
           centerRect(for: pane).contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                // A wide bar snaps to the top edge, a tall strip to the right.
                let preset: ClockSettings.PositionPreset =
                    ClockSettings.shared.verticalLayout ? .rightCenter : .topCenter
                NotificationCenter.default.post(name: .moveToPreset,
                                                object: preset)
            }
            return
        }

        if let pane = pane, !ClockSettings.shared.isFullScreen,
           pane.kind == collapseControlPane,
           collapseRect(for: pane).contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                NSHapticFeedbackManager.defaultPerformer.perform(.generic,
                                                                 performanceTime: .now)
                NotificationCenter.default.post(name: .suppressPositionSaves,
                                                object: nil)
                ClockSettings.shared.isCollapsed = true
            }
            return
        }

        if let pane = pane, pane.kind == settingsControlPane, settingsRect(for: pane).contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                NotificationCenter.default.post(name: .openSettings, object: nil)
            }
            return
        }

        if let pane = pane, pane.kind == layoutControlPane, layoutRect(for: pane).contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                ClockSettings.shared.verticalLayout.toggle()
            }
            return
        }

        if let pane = pane, hasResetControl(pane), resetRect(for: pane).contains(loc) {
            if event.clickCount == 1 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                resetPane(pane)
            }
            return
        }

        if event.clickCount == 2 {
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
            NotificationCenter.default.post(name: .openSettings, object: nil)
            return
        }

        guard event.clickCount == 1 else { return }

        let edge: CGFloat = 4
        let nearEdge = loc.x < edge || loc.x > frame.width - edge ||
                       loc.y < edge || loc.y > frame.height - edge
        if nearEdge {
            NotificationCenter.default.post(name: .userDragBegan, object: nil)
            super.mouseDown(with: event)
            return
        }

        let startOrigin = frame.origin
        NotificationCenter.default.post(name: .userDragBegan, object: nil)
        performDrag(with: event)
        scheduleSingleClick(from: startOrigin, togglesTimer: pane?.kind == .primary)
    }

    override func mouseDragged(with event: NSEvent) {
        guard ClockSettings.shared.isCollapsed,
              let startOrigin = orbDragStartOrigin,
              let startMouse = orbDragStartMouse else {
            super.mouseDragged(with: event)
            return
        }

        let current = NSEvent.mouseLocation
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y

        if !orbDragMoved {
            guard dx * dx + dy * dy >= 9 else { return }
            orbDragMoved = true
            NotificationCenter.default.post(name: .userDragBegan, object: nil)
        }

        setFrameOrigin(NSPoint(x: startOrigin.x + dx,
                               y: startOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        guard ClockSettings.shared.isCollapsed,
              orbDragStartOrigin != nil else {
            super.mouseUp(with: event)
            return
        }

        let moved = orbDragMoved
        orbDragStartOrigin = nil
        orbDragStartMouse = nil
        orbDragMoved = false

        guard !moved else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic,
                                                         performanceTime: .now)
        NotificationCenter.default.post(name: .suppressPositionSaves, object: nil)
        ClockSettings.shared.isCollapsed = false
    }

    // Pane order matches ClockView.panes: work time, primary, clock companion.
    private var paneHitAreas: [PaneHitArea] {
        let settings = ClockSettings.shared
        let panes = settings.visiblePaneKinds
        guard !panes.isEmpty else { return [] }

        let count = CGFloat(panes.count)
        if settings.verticalLayout {
            let height = frame.height / count
            return panes.enumerated().map { index, pane in
                // First pane on top, matching the SwiftUI column order.
                PaneHitArea(
                    frame: NSRect(x: 0, y: frame.height - CGFloat(index + 1) * height,
                                  width: frame.width, height: height),
                    kind: pane
                )
            }
        }

        let width = frame.width / count
        return panes.enumerated().map { index, pane in
            PaneHitArea(
                frame: NSRect(x: CGFloat(index) * width, y: 0,
                              width: width, height: frame.height),
                kind: pane
            )
        }
    }

    private func paneHitArea(at point: NSPoint) -> PaneHitArea? {
        paneHitAreas.first { $0.frame.contains(point) }
    }

    private func closeRect(for pane: PaneHitArea) -> NSRect {
        NSRect(x: pane.frame.maxX - controlInset - controlSize,
               y: pane.frame.maxY - controlInset - controlSize,
               width: controlSize,
               height: controlSize)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    private var screenSwitchRect: NSRect {
        NSRect(x: controlInset, y: controlInset, width: controlSize, height: controlSize)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    // Which pane hosts the small controls. The first pane carries settings and
    // the vertical layout switch in its top-left column; the horizontal layout
    // switch sits bottom-left. The middle pane carries the centre action.
    private var settingsControlPane: OverlayPaneKind? {
        paneHitAreas.first?.kind
    }

    private var layoutControlPane: OverlayPaneKind? {
        paneHitAreas.first?.kind
    }

    private var centerControlPane: OverlayPaneKind { .primary }
    private var collapseControlPane: OverlayPaneKind? { paneHitAreas.first?.kind }

    private func settingsRect(for pane: PaneHitArea) -> NSRect {
        let size = controlSize
        return NSRect(x: pane.frame.minX + controlInset,
                      y: pane.frame.maxY - controlInset - size,
                      width: size,
                      height: size)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    private func collapseRect(for pane: PaneHitArea) -> NSRect {
        let s = ClockSettings.shared
        let size = controlSize
        let gap: CGFloat = s.verticalLayout ? 4 : 6
        // In the narrow strip the close action is on the first row and
        // collapse sits directly beneath it. In the wide bar they share one row.
        let x = s.verticalLayout
            ? pane.frame.maxX - controlInset - size
            : pane.frame.maxX - controlInset - controlSize - gap - size
        let y = s.verticalLayout
            ? pane.frame.maxY - controlInset - controlSize - gap - size
            : pane.frame.maxY - controlInset - controlSize + (controlSize - size) / 2
        return NSRect(x: x, y: y,
                      width: size,
                      height: size)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    private func layoutRect(for pane: PaneHitArea) -> NSRect {
        let s = ClockSettings.shared
        if s.verticalLayout {
            let size = controlSize
            return NSRect(x: pane.frame.minX + controlInset,
                          y: pane.frame.maxY - controlInset - size - 4 - size,
                          width: size,
                          height: size)
                .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
        }
        let extra: CGFloat = NSScreen.screens.count > 1 ? controlSize + 6 : 0
        return NSRect(x: pane.frame.minX + controlInset + extra,
                      y: pane.frame.minY + controlInset,
                      width: controlSize,
                      height: controlSize)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    private func centerRect(for pane: PaneHitArea) -> NSRect {
        let x = bottomIsSolo(pane.kind)
            ? pane.frame.midX - controlSize / 2
            : pane.frame.minX + controlInset
        return NSRect(x: x,
                      y: pane.frame.minY + controlInset,
                      width: controlSize,
                      height: controlSize)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    // A vertical pane row with a single action centres it; two actions split.
    private func bottomIsSolo(_ kind: OverlayPaneKind) -> Bool {
        let s = ClockSettings.shared
        guard s.verticalLayout else { return false }
        switch kind {
        case .workTime: return true
        case .primary:  return s.overlayMode == .clock
        case .clock:    return NSScreen.screens.count <= 1
        }
    }

    private func resetRect(for pane: PaneHitArea) -> NSRect {
        // The last horizontal pane leaves room for the click-through button in
        // the corner. In the vertical strip that button sits outside.
        let s = ClockSettings.shared
        let extra: CGFloat = s.visiblePaneKinds.last == pane.kind ? 24 : 0
        let inset = controlInset
        let pairSize = controlSize
        // Vertical: the reset/play button mirrors the left-hand action button,
        // unless it is alone in its row, where it is centred.
        let x = s.verticalLayout
            ? (bottomIsSolo(pane.kind)
                ? pane.frame.midX - pairSize / 2
                : pane.frame.maxX - inset - pairSize)
            : pane.frame.maxX - inset - pairSize - extra
        return NSRect(x: x,
               y: pane.frame.minY + inset,
               width: pairSize,
               height: pairSize)
            .insetBy(dx: -controlHitPadding, dy: -controlHitPadding)
    }

    private func hasResetControl(_ pane: PaneHitArea) -> Bool {
        switch pane.kind {
        case .workTime: return true
        case .primary:  return ClockSettings.shared.overlayMode != .clock
        case .clock:    return false
        }
    }

    private func scheduleSingleClick(from startOrigin: NSPoint, togglesTimer: Bool) {
        pendingSingleClick?.cancel()
        guard togglesTimer else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSingleClick = nil
            let dx = self.frame.origin.x - startOrigin.x
            let dy = self.frame.origin.y - startOrigin.y
            guard dx * dx + dy * dy < 4 else { return }
            guard ClockSettings.shared.overlayMode != .clock else { return }
            self.toggleTimerOrStopwatch()
        }
        pendingSingleClick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval,
                                      execute: work)
    }

    private func closePane(_ pane: PaneHitArea) {
        let settings = ClockSettings.shared
        switch pane.kind {
        case .workTime:
            settings.showWorkTimePane = false
        case .primary:
            settings.showPrimaryPane = false
        case .clock:
            settings.showClockCompanion = false
        }
    }

    private func toggleTimerOrStopwatch() {
        let tc = TimeController.shared
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        switch ClockSettings.shared.overlayMode {
        case .timer:
            switch tc.timerState {
            case .idle:     tc.timerStart()
            case .running:  tc.timerPause()
            case .paused:   tc.timerStart()
            case .finished: tc.breakStart()
            case .breakRunning: tc.breakPause()
            case .breakPaused:  tc.breakResume()
            }
        case .stopwatch:
            switch tc.stopwatchState {
            case .idle:    tc.stopwatchStart()
            case .running: tc.stopwatchPause()
            case .paused:  tc.stopwatchStart()
            }
        case .clock:
            break
        }
    }

    private func resetPane(_ pane: PaneHitArea) {
        let tc = TimeController.shared
        switch pane.kind {
        case .workTime:
            if ClockSettings.shared.workStartManual {
                ClockSettings.shared.resetWorkTimeStart()
            } else {
                ClockSettings.shared.startWorkTimeNow()
            }
        case .primary:
            switch ClockSettings.shared.overlayMode {
            case .timer:     tc.timerReset()
            case .stopwatch: tc.stopwatchReset()
            case .clock:     break
            }
        case .clock:
            ClockSettings.shared.verticalLayout.toggle()
        }
    }
}

// The one control that must keep working in click-through mode, so it lives in
// its own panel instead of the clock window.
final class ClickThroughPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 28, height: 28),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = FirstMouseHostingView(rootView: ClickThroughButtonView())
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
