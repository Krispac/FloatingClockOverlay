import Foundation
import Combine
import UserNotifications
import AppKit
import IOKit

enum TimerRunState {
    case idle, running, paused, finished, breakRunning, breakPaused

    var orbAnimates: Bool {
        switch self {
        case .running, .finished, .breakRunning:
            return true
        case .idle, .paused, .breakPaused:
            return false
        }
    }
}

// Single source of truth for the work timer and the break countdown.
// Accuracy: uses Date arithmetic, not tick-counting.
final class TimeController: ObservableObject {
    static let shared = TimeController()

    // MARK: - Timer
    @Published private(set) var timerState:     TimerRunState = .idle
    @Published private(set) var timerRemaining: TimeInterval  = 0
    // Duration captured when the current countdown starts; settings may change
    // while it is running or paused.
    @Published private(set) var timerTotal: TimeInterval = 0
    // How long ago the countdown hit zero, so the user sees how late the break is.
    @Published private(set) var timerOvertime:  TimeInterval  = 0

    private var timerEndDate:           Date?
    private var timerFinishedAt:        Date?
    private var timerPausedRemaining:   TimeInterval = 0
    private var breakEndDate:           Date?
    private var breakPausedRemaining:   TimeInterval = 0
    private var overdueGongPlayed       = false

    // MARK: - Tick
    private var tickSink: AnyCancellable?
    private var soundSettingSink: AnyCancellable?
    private var workDurationSink: AnyCancellable?
    private var lidMonitor: Timer?
    private var lidWasClosed = false
    private var sleepObserver: NSObjectProtocol?

    private init() {
        let d = settingsDuration
        timerRemaining       = d
        timerTotal           = d
        timerPausedRemaining = d
        restoreTimerIfNeeded()

        lidWasClosed = Self.isLidClosed()
        lidMonitor = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkLid()
        }
        RunLoop.main.add(lidMonitor!, forMode: .common)
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.checkLid()
        }

        tickSink = Timer.publish(every: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.tick() }

        // Published sends before the property is updated, so use the new value.
        workDurationSink = ClockSettings.shared.$workBeforeBreakMinutes
            .dropFirst()
            .sink { [weak self] minutes in
                guard let self, self.timerState == .idle else { return }
                let duration = TimeInterval(max(1, minutes) * 60)
                self.timerPausedRemaining = duration
                self.timerTotal = duration
                self.timerRemaining = duration
            }

        soundSettingSink = ClockSettings.shared.$gongEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { enabled in
                if !enabled { GentleGong.shared.stop() }
            }

        // The offscreen snapshot harness must not ask for notifications.
        if ProcessInfo.processInfo.environment["FCO_HEADLESS_RENDER"] != "1" {
            requestNotificationPermission()
        }
    }

    private static func isLidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return (IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool) ?? false
    }

    func updateLidState(_ closed: Bool) {
        defer { lidWasClosed = closed }
        guard closed && !lidWasClosed else { return }
        if timerState == .running {
            timerPause()
        } else if timerState == .breakRunning {
            breakPause()
        }
    }

    private func checkLid() {
        updateLidState(Self.isLidClosed())
    }

    /// One-shot handoff used when the app is replaced while a timer is active.
    /// The deploy helper writes the current state before relaunching; the new
    /// process consumes it here and removes it so a normal launch stays clean.
    private func restoreTimerIfNeeded() {
        let d = UserDefaults.standard
        guard let payload = d.dictionary(forKey: "timerRestore"),
              let state = payload["state"] as? String
        else { return }
        d.removeObject(forKey: "timerRestore")

        let remaining = max(0, (payload["remaining"] as? Double) ?? 0)
        let overtime = max(0, (payload["overtime"] as? Double) ?? 0)
        overdueGongPlayed = false
        switch state {
        case "running":
            timerTotal = max(settingsDuration, remaining)
            timerPausedRemaining = remaining
            timerRemaining = remaining
            timerEndDate = Date().addingTimeInterval(remaining)
            timerState = .running
        case "paused":
            timerTotal = max(settingsDuration, remaining)
            timerPausedRemaining = remaining
            timerRemaining = remaining
            timerState = .paused
        case "finished":
            timerRemaining = 0
            timerFinishedAt = Date().addingTimeInterval(-overtime)
            timerOvertime = overtime
            timerState = .finished
        case "breakRunning":
            timerTotal = max(breakDuration, remaining)
            breakPausedRemaining = remaining
            timerRemaining = remaining
            breakEndDate = Date().addingTimeInterval(remaining)
            timerState = .breakRunning
        case "breakPaused":
            timerTotal = max(breakDuration, remaining)
            breakPausedRemaining = remaining
            timerRemaining = remaining
            timerState = .breakPaused
        default:
            break
        }

        #if DEBUG
        d.set(state, forKey: "timerRestoreAppliedState")
        d.set(remaining, forKey: "timerRestoreAppliedRemaining")
        #endif
    }

    private func tick() {
        // Timer
        if timerState == .running, let end = timerEndDate {
            let rem = end.timeIntervalSinceNow
            if rem <= 0 {
                timerRemaining       = 0
                timerPausedRemaining = 0
                timerEndDate         = nil
                timerFinishedAt      = Date()
                timerOvertime        = 0
                timerState           = .finished
                overdueGongPlayed    = false
                sendTimerNotification()
                if ClockSettings.shared.gongEnabled {
                    GentleGong.shared.play()
                }
            } else {
                timerRemaining = rem
            }
        } else if timerState == .breakRunning, let end = breakEndDate {
            let rem = end.timeIntervalSinceNow
            if rem <= 0 {
                finishBreak()
            } else {
                timerRemaining = rem
            }
        } else if timerState == .finished, let finished = timerFinishedAt {
            timerOvertime = Date().timeIntervalSince(finished)
            if !overdueGongPlayed, timerOvertime >= TimeInterval(ClockSettings.shared.breakGraceMinutes * 60) {
                overdueGongPlayed = true
                if ClockSettings.shared.gongEnabled {
                    GentleGong.shared.playOverdue()
                }
                #if DEBUG
                let d = UserDefaults.standard
                d.set(d.integer(forKey: "overdueGongTriggeredCount") + 1,
                      forKey: "overdueGongTriggeredCount")
                #endif
            }
        }

    }

    // MARK: - Timer Controls

    func timerStart() {
        guard timerState == .idle || timerState == .paused else { return }
        overdueGongPlayed = false
        if timerState == .idle {
            // Read the fields at the moment of starting, not a value cached
            // before the last edit was committed by the text field.
            timerPausedRemaining = settingsDuration
            timerTotal           = timerPausedRemaining
            timerRemaining       = timerPausedRemaining
        }
        guard timerPausedRemaining > 0 else { return }
        timerEndDate = Date().addingTimeInterval(timerPausedRemaining)
        timerState   = .running
    }

    func timerPause() {
        guard timerState == .running, let end = timerEndDate else { return }
        timerPausedRemaining = max(0, end.timeIntervalSinceNow)
        timerRemaining       = timerPausedRemaining
        timerEndDate         = nil
        timerState           = .paused
    }

    func timerReset() {
        timerEndDate         = nil
        timerFinishedAt      = nil
        timerOvertime        = 0
        breakEndDate         = nil
        breakPausedRemaining = 0
        overdueGongPlayed    = false
        let d                = settingsDuration
        timerTotal           = d
        timerPausedRemaining = d
        timerRemaining       = d
        timerState           = .idle
        GentleGong.shared.stop()
    }

    private var settingsDuration: TimeInterval {
        let s = ClockSettings.shared
        return TimeInterval(max(1, s.workBeforeBreakMinutes) * 60)
    }

    // MARK: - Break Controls

    var isOnBreak: Bool {
        timerState == .breakRunning || timerState == .breakPaused
    }

    var breakDuration: TimeInterval {
        TimeInterval(ClockSettings.shared.breakMinutes * 60)
    }

    // Started only by an explicit click on a finished timer. The finished
    // state is intentionally sticky so the user can finish what they were
    // doing before the break begins.
    func breakStart() {
        guard timerState == .finished else { return }
        overdueGongPlayed = false
        let duration = breakDuration
        guard duration > 0 else {
            timerReset()
            return
        }
        GentleGong.shared.stop()
        timerFinishedAt      = nil
        timerOvertime        = 0
        breakPausedRemaining = duration
        timerTotal           = duration
        timerRemaining       = duration
        breakEndDate         = Date().addingTimeInterval(duration)
        timerState           = .breakRunning
    }

    func breakPause() {
        guard timerState == .breakRunning, let end = breakEndDate else { return }
        breakPausedRemaining = max(0, end.timeIntervalSinceNow)
        breakEndDate         = nil
        timerRemaining       = breakPausedRemaining
        timerState           = .breakPaused
    }

    func breakResume() {
        guard timerState == .breakPaused else { return }
        guard breakPausedRemaining > 0 else {
            timerReset()
            return
        }
        breakEndDate = Date().addingTimeInterval(breakPausedRemaining)
        timerState   = .breakRunning
    }

    /// Manual mode switch: enter a fresh break now, from work or from a break.
    /// The work counter pauses for the break, the same way `breakStart()` does.
    func breakStartNow() {
        let duration = breakDuration
        guard duration > 0 else {
            timerReset()
            return
        }
        GentleGong.shared.stop()
        overdueGongPlayed    = false
        timerEndDate         = nil
        timerFinishedAt      = nil
        timerOvertime        = 0
        timerPausedRemaining = 0
        breakPausedRemaining = duration
        timerTotal           = duration
        timerRemaining       = duration
        breakEndDate         = Date().addingTimeInterval(duration)
        timerState           = .breakRunning
    }

    func finishBreak() {
        breakEndDate         = nil
        breakPausedRemaining = 0
        overdueGongPlayed    = false
        let d                = settingsDuration
        timerTotal           = d
        timerPausedRemaining = d
        timerRemaining       = d
        timerState           = .idle
        // No gong by default: the problem is missed breaks, not long ones.
        if ClockSettings.shared.breakEndSoundEnabled && ClockSettings.shared.gongEnabled {
            GentleGong.shared.play()
        }
    }

    /// Explicit escape hatch for the long-press gesture on the break dial.
    func endBreakEarly() {
        guard timerState == .breakRunning || timerState == .breakPaused else { return }
        finishBreak()
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func sendTimerNotification() {
        let content       = UNMutableNotificationContent()
        content.title     = "Czas na przerwę"
        content.body      = "Timer dobiegł końca. Kliknij tarczę, gdy będziesz gotowy zacząć przerwę."
        // The app plays its own gentle low gong. Keeping the system
        // notification silent avoids a second, harsher alert.
        content.sound     = nil
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
// MARK: - Gentle meditation gong

// Low, warm yoga-room gong strikes (A2). The finish reminder uses two strikes
// ten seconds apart. The overdue reminder uses the same strike twice seven
// seconds apart, so the first strike rings out before the second starts, at
// 1.5x volume. Each strike is built from a soft fundamental, a slowly beating
// twin and a few quietly decaying partials. The sound is synthesised once in
// memory, so the app carries no audio asset and nothing depends on the system
// alert sounds.
final class GentleGong {
    static let shared = GentleGong()

    private let normalVolume: Float = 0.48
    private let overdueVolume: Float = 0.72   // 1.5x normal
    private var sound: NSSound?
    private var secondStrike: DispatchWorkItem?
    private lazy var audioData = Self.makeWAVData()

    private init() {}

    func play() {
        stop()
        let volume = normalVolume * volumeScale
        playStrike(volume: volume)
        scheduleSecondStrike(after: 10, volume: volume)
    }

    /// A clearer reminder that the grace period for starting a break is over.
    func playOverdue() {
        stop()
        let volume = overdueVolume * volumeScale
        playStrike(volume: volume)
        scheduleSecondStrike(after: 7, volume: volume)
    }

    private var volumeScale: Float {
        Float(min(max(ClockSettings.shared.gongVolume, 0), 1))
    }

    private func scheduleSecondStrike(after delay: TimeInterval, volume: Float) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.secondStrike = nil
            self.playStrike(volume: volume)
        }
        secondStrike = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func playStrike(volume: Float) {
        sound?.stop()
        guard let sound = NSSound(data: audioData) else { return }
        sound.volume = volume
        sound.play()
        self.sound = sound
    }

    func stop() {
        secondStrike?.cancel()
        secondStrike = nil
        sound?.stop()
        sound = nil
    }

    // MARK: Synthesis

    private struct Strike {
        let frequency: Double
        let duration: Double

        // ratio, relative level, decay rate. The near-unison pair gives a slow,
        // gentle beat; the inharmonic upper partials add the gong shimmer.
        private static let partials: [(ratio: Double, amplitude: Double, decay: Double)] = [
            (1.000, 0.95, 0.42),
            (1.004, 0.28, 0.44),
            (2.000, 0.28, 0.60),
            (2.760, 0.12, 0.80),
            (4.070, 0.06, 1.05),
            (5.430, 0.03, 1.30),
        ]

        func sample(at time: Double) -> Double {
            guard time >= 0, time < duration else { return 0 }

            let attack  = 0.12
            let release = 0.90
            let fadeIn  = smoothstep(time / attack)
            let fadeOut = smoothstep((duration - time) / release)

            var body = 0.0
            for partial in Self.partials {
                let envelope = exp(-partial.decay * time)
                body += partial.amplitude * envelope
                    * sin(2 * .pi * frequency * partial.ratio * time)
            }
            return 0.16 * fadeIn * fadeOut * body
        }

        private func smoothstep(_ value: Double) -> Double {
            let t = min(max(value, 0), 1)
            return t * t * (3 - 2 * t)
        }
    }

    private static func makeWAVData() -> Data {
        let sampleRate = 44_100
        let strike = Strike(frequency: 110.00, duration: 6.0) // A2
        let totalDuration = strike.duration
        let frameCount = Int(totalDuration * Double(sampleRate))

        var samples = [Int16]()
        samples.reserveCapacity(frameCount)
        for frame in 0..<frameCount {
            let time = Double(frame) / Double(sampleRate)
            var value = strike.sample(at: time)
            value = min(max(value, -1), 1)
            samples.append(Int16(value * 32_767))
        }

        var data = Data()
        let bytesPerSample = 2
        let dataSize = samples.count * bytesPerSample

        func appendASCII(_ value: String) {
            data.append(value.data(using: .ascii)!)
        }
        func appendUInt16(_ value: UInt16) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        func appendUInt32(_ value: UInt32) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendUInt32(UInt32(36 + dataSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32(16)
        appendUInt16(1) // PCM
        appendUInt16(1) // mono
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * bytesPerSample))
        appendUInt16(UInt16(bytesPerSample))
        appendUInt16(16)
        appendASCII("data")
        appendUInt32(UInt32(dataSize))
        for sample in samples {
            var littleEndian = sample.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
