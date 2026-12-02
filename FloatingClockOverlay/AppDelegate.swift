import AppKit
import Carbon
import CoreText

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var clockWindowController: ClockWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var statusItem: NSStatusItem?

    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?

    private var showHideItem: NSMenuItem?
    private var clickThroughItem: NSMenuItem?
    private var launchAtLoginItem: NSMenuItem?
    private var verticalLayoutItem: NSMenuItem?
    private var centerTopItem: NSMenuItem?
    private var collapseItem: NSMenuItem?

    private var allowQuit = false

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        registerBundledFonts()
        clockWindowController = ClockWindowController()
        setupStatusBar()
        setupClickThroughHotKey()

        if !ForkConfig.disablesUpstreamServices {
            InstallTracker.trackFirstLaunchIfNeeded()
            UpdateChecker.startAutomaticChecks()
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(quitApp),
            name: .quitApp, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(openSettings),
            name: .openSettings, object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        clockWindowController?.savePosition()
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
    }

    private func registerBundledFonts() {
        guard let url = Bundle.main.url(forResource: "OxaniumRoman-Regular", withExtension: "ttf") else {
            NSLog("FloatingClock: Oxanium font missing from bundle")
            return
        }
        var error: Unmanaged<CFError>?
        if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
            NSLog("FloatingClock: could not register Oxanium: \(String(describing: error))")
        }
    }

    // ── Termination gate: only our explicit Quit path may exit ───────────────
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        allowQuit || isSystemQuit() ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func isSystemQuit() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass,
              event.eventID == kAEQuitApplication else { return false }
        if let reason = event.attributeDescriptor(forKeyword: kAEQuitReason)?.enumCodeValue,
           [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAEShowShutdownDialog,
            kAERestart, kAEShutDown].map({ OSType($0) }).contains(reason) {
            return true
        }
        if let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value,
           let sender = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier,
           sender == "com.apple.systempreferences" || sender == "com.apple.Settings" {
            return true
        }
        return false
    }

    @objc private func quitApp() {
        clockWindowController?.savePosition()
        allowQuit = true
        NSApp.terminate(nil)
    }

    // MARK: - Click-through hotkey (⌥⌘P)

    private func setupClickThroughHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData -> OSStatus in
            guard let userData else { return noErr }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { delegate.toggleClickThrough() }
            return noErr
        }, 1, &eventType, selfPtr, &hotKeyHandler)

        let hotKeyID = EventHotKeyID(signature: OSType(0x46434F32), id: 1)
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_P),
            UInt32(cmdKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status != noErr {
            NSLog("FloatingClock: ⌥⌘P hotkey unavailable (status \(status)); menu bar still works")
        }
    }

    // MARK: - Status bar

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.button?.image = NSImage(
            systemSymbolName: "clock.fill",
            accessibilityDescription: "Floating Clock Overlay"
        )

        let menu = NSMenu()
        menu.delegate = self

        let show = NSMenuItem(title: "Pokaż zegar", action: #selector(toggleVisibility), keyEquivalent: "")
        show.target = self
        showHideItem = show
        menu.addItem(show)

        let ct = NSMenuItem(title: "Przenikanie kliknięć", action: #selector(toggleClickThrough), keyEquivalent: "p")
        ct.keyEquivalentModifierMask = [.command, .option]
        ct.target = self
        clickThroughItem = ct
        menu.addItem(ct)
        menu.addItem(.separator())

        let vertical = NSMenuItem(title: "Układ pionowy", action: #selector(toggleVerticalLayout), keyEquivalent: "")
        vertical.target = self
        verticalLayoutItem = vertical
        menu.addItem(vertical)

        let centerTop = NSMenuItem(title: "Wyśrodkuj", action: #selector(centerAtTop), keyEquivalent: "")
        centerTop.target = self
        centerTopItem = centerTop
        menu.addItem(centerTop)

        let screen = NSMenuItem(title: "Przenieś na inny ekran", action: #selector(moveToOtherDisplay), keyEquivalent: "")
        screen.target = self
        menu.addItem(screen)

        let collapse = NSMenuItem(title: "Zwiń do kuli", action: #selector(collapseToOrb), keyEquivalent: "")
        collapse.target = self
        collapseItem = collapse
        menu.addItem(collapse)
        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Ustawienia…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let loginItem = NSMenuItem(title: "Uruchamiaj przy logowaniu", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        launchAtLoginItem = loginItem
        menu.addItem(loginItem)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Zamknij Floating Clock Overlay", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem?.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let s = ClockSettings.shared
        showHideItem?.title = s.isVisible ? "Ukryj zegar" : "Pokaż zegar"
        clickThroughItem?.title = s.isClickThrough
            ? "Przenikanie kliknięć: WŁ. · ⌥⌘P"
            : "Przenikanie kliknięć: WYŁ. · ⌥⌘P"
        clickThroughItem?.state = s.isClickThrough ? .on : .off
        verticalLayoutItem?.state = s.verticalLayout ? .on : .off
        verticalLayoutItem?.title = s.verticalLayout ? "Układ poziomy" : "Układ pionowy"
        centerTopItem?.title = s.verticalLayout ? "Przyklej do prawej" : "Przyklej do góry"
        collapseItem?.title = s.isCollapsed ? "Rozwiń zegar" : "Zwiń do kuli"
        launchAtLoginItem?.state = s.launchAtLogin ? .on : .off
    }

    // MARK: - Actions

    @objc private func openSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController()
        }
        settingsWindowController?.show()
    }

    @objc private func toggleVisibility() {
        clockWindowController?.savePosition()
        ClockSettings.shared.isVisible.toggle()
    }

    @objc private func toggleClickThrough() {
        ClockSettings.shared.isClickThrough.toggle()
    }

    @objc private func centerAtTop() {
        let preset: ClockSettings.PositionPreset =
            ClockSettings.shared.verticalLayout ? .rightCenter : .topCenter
        NotificationCenter.default.post(name: .moveToPreset, object: preset)
    }

    @objc private func moveToOtherDisplay() {
        NotificationCenter.default.post(name: .switchScreen, object: nil)
    }

    @objc private func collapseToOrb() {
        let s = ClockSettings.shared
        if s.isCollapsed {
            if !s.isVisible { s.isVisible = true }
            V2Action.expand.post()
        } else {
            V2Action.collapse.post()
        }
    }

    @objc private func toggleVerticalLayout() {
        ClockSettings.shared.verticalLayout.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        let s = ClockSettings.shared
        s.launchAtLogin.toggle()
        s.applyLaunchAtLogin(s.launchAtLogin)
    }
}
