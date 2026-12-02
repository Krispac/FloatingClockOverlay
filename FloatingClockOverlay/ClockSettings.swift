import SwiftUI
import Combine
import ServiceManagement
import CoreGraphics

/// Single source of truth for the v2 clock. The old theme, size, stopwatch and
/// multi-pane settings are intentionally gone: a v2 clock is always the same
/// three-dial panel in either a horizontal or a vertical arrangement.
final class ClockSettings: ObservableObject {
    static let shared = ClockSettings()

    // MARK: - Visibility and window
    @Published var isVisible: Bool
    @Published var isClickThrough: Bool
    @Published var launchAtLogin: Bool
    @Published var isCollapsed: Bool
    @Published var verticalLayout: Bool

    // MARK: - Work / break model
    @Published var workBeforeBreakMinutes: Int
    @Published var breakMinutes: Int
    @Published var breakGraceMinutes: Int
    @Published var dailyWorkLimitHours: Int
    @Published var breakColorIsGreen: Bool
    @Published var gongEnabled: Bool
    @Published var gongVolume: Double
    @Published var breakEndSoundEnabled: Bool

    // MARK: - Work start
    @Published var workStartManual: Bool
    @Published var workStartManualDay: String
    @Published var workStartHour: Int
    @Published var workStartMinute: Int
    @Published var workSessionStart: Date
    @Published var workStartOverride: Date?
    @Published var workBreakAccumulated: Double
    @Published var workBreakStartedAt: Double

    // MARK: - Saved window position
    @Published var windowX: Double
    @Published var windowY: Double
    @Published var windowScreenOffsetX: Double
    @Published var windowScreenOffsetY: Double
    @Published var windowScreenName: String
    @Published var windowScreenID: Int

    private var cancellables = Set<AnyCancellable>()
    private var dayChangeObserver: NSObjectProtocol?

    private init() {
        let d = UserDefaults.standard
        func bool(_ key: String, default def: Bool) -> Bool {
            d.object(forKey: key) != nil ? d.bool(forKey: key) : def
        }
        func dbl(_ key: String, default def: Double) -> Double {
            d.object(forKey: key) != nil ? d.double(forKey: key) : def
        }
        func int(_ key: String, default def: Int) -> Int {
            d.object(forKey: key) != nil ? d.integer(forKey: key) : def
        }
        func str(_ key: String) -> String? { d.string(forKey: key) }

        isVisible      = bool("isVisible", default: true)
        isClickThrough = bool("isClickThrough", default: false)
        launchAtLogin  = bool("launchAtLogin", default: false)
        isCollapsed    = bool("isCollapsed", default: false)
        verticalLayout = bool("verticalLayout", default: false)

        // Existing v1 installations had click-through on by default. That
        // silently blocked the timer's primary click, so apply the new safe
        // default once when the v2 build first starts.
        if d.object(forKey: "v2.didMigrate") == nil {
            isClickThrough = false
            d.set(false, forKey: "isClickThrough")
            d.set(true, forKey: "v2.didMigrate")
        }

        let legacyMinutes = max(0, int("timerHours", default: 0) * 60 + int("timerMinutes", default: 0))
        if d.object(forKey: "workBeforeBreakMinutes") != nil {
            workBeforeBreakMinutes = min(180, max(5, d.integer(forKey: "workBeforeBreakMinutes")))
        } else {
            workBeforeBreakMinutes = min(180, max(5, legacyMinutes > 0 ? legacyMinutes : 45))
        }
        breakMinutes          = min(60, max(1, int("breakMinutes", default: 5)))
        breakGraceMinutes     = min(60, max(5, int("breakGraceMinutes", default: 15)))
        dailyWorkLimitHours   = min(16, max(1, int("dailyWorkLimitHours", default: 8)))
        breakColorIsGreen     = bool("breakColorIsGreen", default: true)
        gongEnabled           = bool("gongEnabled", default: true)
        gongVolume            = min(1, max(0, dbl("gongVolume", default: 1)))
        breakEndSoundEnabled  = bool("breakEndSoundEnabled", default: false)
        workBreakAccumulated  = max(0, dbl("workBreakAccumulated", default: 0))
        workBreakStartedAt    = max(0, dbl("workBreakStartedAt", default: 0))

        workStartManual    = bool("workStartManual", default: false)
        workStartManualDay = str("workStartManualDay") ?? ""
        workStartHour      = min(23, max(0, int("workStartHour", default: 8)))
        workStartMinute    = min(59, max(0, int("workStartMinute", default: 0)))

        let now = Date()
        let storedStart = dbl("workSessionStart", default: 0)
        let candidateStart = storedStart > 0 ? Date(timeIntervalSince1970: storedStart) : now
        let resolvedStart = Self.normalizedWorkSessionStart(candidateStart, now: now)
        workSessionStart = resolvedStart

        let storedOverride = dbl("workStartOverride", default: 0)
        let candidateOverride = storedOverride > 0 ? Date(timeIntervalSince1970: storedOverride) : nil
        if let candidateOverride,
           Calendar.current.isDate(candidateOverride, inSameDayAs: now),
           candidateOverride <= now {
            workStartOverride = candidateOverride
        } else {
            workStartOverride = nil
        }

        let startComponents = Calendar.current.dateComponents([.hour, .minute], from: resolvedStart)
        if d.object(forKey: "workStartHour") == nil {
            workStartHour = startComponents.hour ?? 8
        }
        if d.object(forKey: "workStartMinute") == nil {
            workStartMinute = startComponents.minute ?? 0
        }

        windowX             = dbl("windowX", default: -1)
        windowY             = dbl("windowY", default: -1)
        windowScreenOffsetX = dbl("windowScreenOffsetX", default: 0)
        windowScreenOffsetY = dbl("windowScreenOffsetY", default: 0)
        windowScreenName    = str("windowScreenName") ?? ""
        windowScreenID      = Int(dbl("windowScreenID", default: 0))

        if workStartManual && workStartManualDay != Self.dayKey(now) {
            workStartManual = false
            d.set(false, forKey: "workStartManual")
        }

        setupPersistence()
        d.set(workSessionStart.timeIntervalSince1970, forKey: "workSessionStart")
        if let override = workStartOverride {
            d.set(override.timeIntervalSince1970, forKey: "workStartOverride")
        } else {
            d.removeObject(forKey: "workStartOverride")
        }

        refreshWorkSessionStartFromSystemLog()
    }

    // MARK: - Persistence

    private func setupPersistence() {
        let d = UserDefaults.standard
        $isVisible        .dropFirst().sink { d.set($0, forKey: "isVisible") }.store(in: &cancellables)
        $isClickThrough   .dropFirst().sink { d.set($0, forKey: "isClickThrough") }.store(in: &cancellables)
        $launchAtLogin    .dropFirst().sink { d.set($0, forKey: "launchAtLogin") }.store(in: &cancellables)
        $isCollapsed      .dropFirst().sink { d.set($0, forKey: "isCollapsed") }.store(in: &cancellables)
        $verticalLayout   .dropFirst().sink { d.set($0, forKey: "verticalLayout") }.store(in: &cancellables)
        $workBeforeBreakMinutes.dropFirst().sink { d.set($0, forKey: "workBeforeBreakMinutes") }.store(in: &cancellables)
        $breakMinutes     .dropFirst().sink { d.set($0, forKey: "breakMinutes") }.store(in: &cancellables)
        $breakGraceMinutes.dropFirst().sink { d.set($0, forKey: "breakGraceMinutes") }.store(in: &cancellables)
        $dailyWorkLimitHours.dropFirst().sink { d.set($0, forKey: "dailyWorkLimitHours") }.store(in: &cancellables)
        $breakColorIsGreen.dropFirst().sink { d.set($0, forKey: "breakColorIsGreen") }.store(in: &cancellables)
        $gongEnabled      .dropFirst().sink { d.set($0, forKey: "gongEnabled") }.store(in: &cancellables)
        $gongVolume       .dropFirst().sink { d.set($0, forKey: "gongVolume") }.store(in: &cancellables)
        $breakEndSoundEnabled.dropFirst().sink { d.set($0, forKey: "breakEndSoundEnabled") }.store(in: &cancellables)
        $workStartManual  .dropFirst().sink { d.set($0, forKey: "workStartManual") }.store(in: &cancellables)
        $workStartManualDay.dropFirst().sink { d.set($0, forKey: "workStartManualDay") }.store(in: &cancellables)
        $workStartHour    .dropFirst().sink { d.set($0, forKey: "workStartHour") }.store(in: &cancellables)
        $workStartMinute  .dropFirst().sink { d.set($0, forKey: "workStartMinute") }.store(in: &cancellables)
        $workSessionStart .dropFirst().sink { d.set($0.timeIntervalSince1970, forKey: "workSessionStart") }.store(in: &cancellables)
        $workStartOverride.dropFirst().sink { date in
            if let date {
                d.set(date.timeIntervalSince1970, forKey: "workStartOverride")
            } else {
                d.removeObject(forKey: "workStartOverride")
            }
        }.store(in: &cancellables)
        $workBreakAccumulated.dropFirst().sink { d.set($0, forKey: "workBreakAccumulated") }.store(in: &cancellables)
        $workBreakStartedAt.dropFirst().sink { d.set($0, forKey: "workBreakStartedAt") }.store(in: &cancellables)
        $windowX          .dropFirst().sink { d.set($0, forKey: "windowX") }.store(in: &cancellables)
        $windowY          .dropFirst().sink { d.set($0, forKey: "windowY") }.store(in: &cancellables)
        $windowScreenOffsetX.dropFirst().sink { d.set($0, forKey: "windowScreenOffsetX") }.store(in: &cancellables)
        $windowScreenOffsetY.dropFirst().sink { d.set($0, forKey: "windowScreenOffsetY") }.store(in: &cancellables)
        $windowScreenName .dropFirst().sink { d.set($0, forKey: "windowScreenName") }.store(in: &cancellables)
        $windowScreenID   .dropFirst().sink { d.set(Double($0), forKey: "windowScreenID") }.store(in: &cancellables)

        // Turning the manual start on, or editing its time, pins it to today.
        $workStartManual.dropFirst().sink { [weak self] on in
            if on { self?.markManualStartToday() }
        }.store(in: &cancellables)
        $workStartHour.dropFirst().sink { [weak self] _ in self?.markManualStartToday() }.store(in: &cancellables)
        $workStartMinute.dropFirst().sink { [weak self] _ in self?.markManualStartToday() }.store(in: &cancellables)

        dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshWorkSessionStartIfNeeded(requireAwakeDisplay: true)
        }
    }

    // MARK: - System helpers

    func applyLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            try? enabled ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        }
    }

    private static func normalizedWorkSessionStart(_ candidate: Date, now: Date) -> Date {
        let calendar = Calendar.current
        guard calendar.isDate(candidate, inSameDayAs: now), candidate <= now else {
            return now
        }
        return candidate
    }

    static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func markManualStartToday() {
        let key = Self.dayKey(Date())
        if workStartManualDay != key { workStartManualDay = key }
    }

    private static func hasAwakeDisplay() -> Bool {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayIsAsleep(CGDirectDisplayID(number.uint32Value)) == 0
        }
    }

    /// Starts a new daily session after midnight or after the first full screen
    /// wake of the day. A DarkWake maintenance event must not start the day.
    func refreshWorkSessionStartIfNeeded(now: Date = Date(), requireAwakeDisplay: Bool = false) {
        if requireAwakeDisplay && !Self.hasAwakeDisplay() { return }
        let calendar = Calendar.current
        if workStartManual && workStartManualDay != Self.dayKey(now) {
            workStartManual = false
        }
        if let override = workStartOverride, !calendar.isDate(override, inSameDayAs: now) {
            workStartOverride = nil
        }
        let startsNewDay = !calendar.isDate(workSessionStart, inSameDayAs: now) || workSessionStart > now
        if startsNewDay {
            workSessionStart = now
            workBreakAccumulated = 0
            workBreakStartedAt = 0
            refreshWorkSessionStartFromSystemLog(now: now)
        }
    }

    // MARK: - Work start

    func workStartDate(now: Date = Date()) -> Date {
        if workStartManual && workStartManualDay == Self.dayKey(now) {
            let calendar = Calendar.current
            var components = calendar.dateComponents([.year, .month, .day], from: now)
            components.hour = min(23, max(0, workStartHour))
            components.minute = min(59, max(0, workStartMinute))
            components.second = 0
            let manual = calendar.date(from: components) ?? now
            if manual <= now { return manual }
            if calendar.isDate(workSessionStart, inSameDayAs: now), workSessionStart <= now {
                return workSessionStart
            }
            return now
        }

        if let override = workStartOverride,
           Calendar.current.isDate(override, inSameDayAs: now),
           override <= now {
            return override
        }

        let calendar = Calendar.current
        guard calendar.isDate(workSessionStart, inSameDayAs: now),
              workSessionStart <= now
        else { return now }
        return workSessionStart
    }

    /// Work seconds today, excluding time spent on breaks. While a break is
    /// running the counter stands still, so the dial does not grow during rest.
    func workElapsedSeconds(now: Date = Date()) -> TimeInterval {
        let runningBreak = workBreakStartedAt > 0
            ? max(0, now.timeIntervalSince1970 - workBreakStartedAt)
            : 0
        let paused = workBreakAccumulated + runningBreak
        return max(0, now.timeIntervalSince(workStartDate(now: now)) - paused)
    }

    /// The pane intentionally has no seconds and rounds DOWN to full quarter
    /// hours. Starting a day at 0:15 after two minutes made work look further
    /// along than it really was.
    func workElapsedRoundedMinutes(now: Date = Date()) -> Int {
        Int(floor(workElapsedSeconds(now: now) / 900.0)) * 15
    }

    func beginWorkPause(now: Date = Date()) {
        guard workBreakStartedAt == 0 else { return }
        workBreakStartedAt = now.timeIntervalSince1970
    }

    func endWorkPause(now: Date = Date()) {
        guard workBreakStartedAt > 0 else { return }
        workBreakAccumulated += max(0, now.timeIntervalSince1970 - workBreakStartedAt)
        workBreakStartedAt = 0
    }

    func workStartClockString(now: Date = Date()) -> String {
        Self.clockFormatter.string(from: workStartDate(now: now))
    }

    func startWorkTimeNow(now: Date = Date()) {
        refreshWorkSessionStartIfNeeded(now: now)
        workStartManual = false
        workStartOverride = now
        workBreakAccumulated = 0
        workBreakStartedAt = 0
    }

    /// Manual start for today only; tomorrow falls back to the first wake.
    func setWorkStart(hour: Int, minute: Int, now: Date = Date()) {
        workStartManual = true
        workStartHour = min(23, max(0, hour))
        workStartMinute = min(59, max(0, minute))
        markManualStartToday()
        workBreakAccumulated = 0
        workBreakStartedAt = 0
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "pl_PL")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    enum PositionPreset {
        case topCenter, rightCenter, topLeft, topRight, bottomLeft, bottomRight, center, reset
    }

    // MARK: - Automatic work start from the power log

    /// The app only sees a wake while it is running. A relaunch later in the
    /// day would otherwise start counting from that relaunch, so recover the
    /// first real start of the day from the power log.
    func refreshWorkSessionStartFromSystemLog(now: Date = Date()) {
        let key = Self.dayKey(now)
        DispatchQueue.global(qos: .utility).async {
            guard let wake = Self.firstSystemStartToday(dayKey: key) else { return }
            DispatchQueue.main.async {
                guard wake <= Date(),
                      Calendar.current.isDate(wake, inSameDayAs: Date())
                else { return }
                if self.workSessionStart > wake {
                    self.workSessionStart = wake
                }
            }
        }
    }

    private static func firstSystemStartToday(dayKey: String) -> Date? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "log"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current

        let wakePattern = #"\sWake\s+Wake from"#
        let bootPattern = #"\sStart\s+powerd process is started"#
        let displayOnPattern = #"\sNotification\s+Display is turned on"#
        var earliestWakeOrBoot: Date?
        var earliestDisplayOn: Date?
        for line in text.split(separator: "\n") where line.hasPrefix(dayKey) {
            let isFullWake = line.range(of: wakePattern, options: .regularExpression) != nil
            let isBoot = line.range(of: bootPattern, options: .regularExpression) != nil
            let isDisplayOn = line.range(of: displayOnPattern, options: .regularExpression) != nil
            guard isFullWake || isBoot || isDisplayOn else { continue }
            guard let date = formatter.date(from: String(line.prefix(19))) else { continue }
            if isFullWake || isBoot {
                if earliestWakeOrBoot == nil || date < earliestWakeOrBoot! {
                    earliestWakeOrBoot = date
                }
            } else if earliestDisplayOn == nil || date < earliestDisplayOn! {
                earliestDisplayOn = date
            }
        }
        return earliestWakeOrBoot ?? earliestDisplayOn
    }
}

extension Notification.Name {
    static let quitApp = Notification.Name("FloatingClock.quitApp")
    static let openSettings = Notification.Name("FloatingClock.openSettings")
    static let moveToPreset = Notification.Name("FloatingClock.moveToPreset")
    static let switchScreen = Notification.Name("FloatingClock.switchScreen")
    static let toggleClickThrough = Notification.Name("FloatingClock.toggleClickThrough")
}
