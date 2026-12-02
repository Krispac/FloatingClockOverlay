import SwiftUI
import AppKit
import Combine

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(cleaned, radix: 16) ?? 0
        self.init(
            red:   Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue:  Double(value & 0xFF) / 255
        )
    }
}

// MARK: - Design tokens (HANDOFF-zegar-v2.md §2, §3, §8)

enum V2 {
    enum Size {
        static let panelHorizontal = CGSize(width: 392, height: 136)
        static let panelVertical   = CGSize(width: 108, height: 308)
        static let dialHorizontal: CGFloat = 104
        static let dialVertical:   CGFloat = 88
        static let gapHorizontal:  CGFloat = 20
        static let gapVertical:    CGFloat = 12
        static let padHorizontalX: CGFloat = 20
        static let padHorizontalY: CGFloat = 16
        static let padVertical:    CGFloat = 10
        static let cornerRadius:   CGFloat = 28
        static let ringWidth:      CGFloat = 5

        static let barHorizontal = CGSize(width: 336, height: 44)
        static let barVertical   = CGSize(width: 44, height: panelVertical.height)
        static let barGap: CGFloat = 8

        static let orb:       CGFloat = 56
        static let orbWindow: CGFloat = 84
    }

    enum Palette {
        static let navy        = Color(hex: "0A162E")
        static let panelGradient = LinearGradient(
            colors: [
                Color(hex: "081A36").opacity(0.32),
                Color(hex: "030B18").opacity(0.48),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        static let barTint     = navy.opacity(0.58)
        static let popoverTint = Color(hex: "0C1A34").opacity(0.86)
        static let border      = Color.white.opacity(0.07)
        static let ringTrack   = Color(red: 140/255, green: 165/255, blue: 210/255).opacity(0.16)
        static let progress    = Color(hex: "2A486E")
        static let alert       = Color(hex: "8E2A3B")
        static let breakGreen  = Color(hex: "22774A")
        static let breakYellow = Color(hex: "9A7614")
        static let readyRing   = Color(red: 200/255, green: 165/255, blue: 210/255).opacity(0.55)
        static let digits      = Color(hex: "CDD9EC")
        static let secondary   = Color(hex: "8DA2C2")
        static let icon        = Color(hex: "A9BBD6")
        static let alertText   = Color(hex: "D98896")
        static let breakText   = Color(hex: "5BB585")
        static let yellowText  = Color(hex: "CFAE52")
        static let lilac       = Color(hex: "C9A8D2")
        static let alertFill   = Color(red: 100/255, green: 20/255, blue: 35/255).opacity(0.26)
        static let alertTrack  = Color(red: 160/255, green: 50/255, blue: 70/255).opacity(0.20)
    }

    static func digits(_ size: CGFloat) -> Font {
        .custom("OxaniumRoman-Regular", size: size)
    }

    static func tracking(_ size: CGFloat) -> CGFloat { -size * 0.01 }
}

enum V2Action: String {
    case resetTimer
    case toggleLayout
    case switchScreen
    case center
    case toggleClickThrough
    case settings
    case collapse
    case expand
    case close
}

extension Notification.Name {
    static let v2Action = Notification.Name("FloatingClock.v2Action")
}

// The long-press progress lives outside the timer model so the countdown stays
// untouched when the user just rests a finger on the dial.
final class V2UIState: ObservableObject {
    static let shared = V2UIState()
    @Published var breakHoldProgress: CGFloat = 0
}

final class V2ClockTicker: ObservableObject {
    static let shared = V2ClockTicker()
    @Published private(set) var now = Date()

    private var timer: Timer?

    private init() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.now = Date()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
    }
}

// MARK: - Live background blur

struct V2Material: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

// MARK: - Root

struct ClockV2RootView: View {
    @ObservedObject private var s = ClockSettings.shared

    var body: some View {
        Group {
            if s.isCollapsed {
                NebulaOrbView()
                    .overlay(V2OrbInteractionLayer())
                    .contextMenu { V2ContextMenuContent() }
            } else {
                V2PanelView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Orb hit-testing

private final class V2OrbHitView: NSView {
    private var startOrigin: NSPoint?
    private var startMouse: NSPoint?
    private var moved = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        startOrigin = window.frame.origin
        startMouse = screenPoint(for: event)
        moved = false
        window.isMovableByWindowBackground = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let startOrigin, let startMouse else {
            super.mouseDragged(with: event)
            return
        }
        let current = screenPoint(for: event)
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y
        if !moved {
            guard dx * dx + dy * dy >= 9 else { return }
            moved = true
        }
        window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        let endMouse = screenPoint(for: event)
        let distanceX = startMouse.map { endMouse.x - $0.x } ?? 0
        let distanceY = startMouse.map { endMouse.y - $0.y } ?? 0
        let movedFarEnough = distanceX * distanceX + distanceY * distanceY >= 9
        let windowWasMoved = startOrigin.map { window?.frame.origin != $0 } ?? false
        let shouldExpand = !moved && !movedFarEnough && !windowWasMoved
        startOrigin = nil
        startMouse = nil
        moved = false
        guard shouldExpand else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        V2Action.expand.post()
    }

    private func screenPoint(for event: NSEvent) -> NSPoint {
        guard let window else { return NSEvent.mouseLocation }
        return window.convertPoint(toScreen: event.locationInWindow)
    }
}

private struct V2OrbInteractionLayer: NSViewRepresentable {
    func makeNSView(context: Context) -> V2OrbHitView { V2OrbHitView() }
    func updateNSView(_ nsView: V2OrbHitView, context: Context) {}
}

// MARK: - Panel

struct V2PanelView: View {
    @ObservedObject private var s = ClockSettings.shared
    @ObservedObject private var tc = TimeController.shared

    var body: some View {
        let vertical = s.verticalLayout
        let dial = vertical ? V2.Size.dialVertical : V2.Size.dialHorizontal

        ZStack {
            V2Material(material: .underWindowBackground)
            V2.Palette.panelGradient
            content(dial: dial, vertical: vertical)
        }
        .clipShape(RoundedRectangle(cornerRadius: V2.Size.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: V2.Size.cornerRadius, style: .continuous)
                .strokeBorder(V2.Palette.border, lineWidth: 1)
        )
        .contextMenu { V2ContextMenuContent() }
    }

    @ViewBuilder
    private func content(dial: CGFloat, vertical: Bool) -> some View {
        if vertical {
            VStack(spacing: V2.Size.gapVertical) {
                WorkDialView(diameter: dial, vertical: true)
                TimerDialView(diameter: dial, vertical: true)
                ClockDialView(diameter: dial, vertical: true)
            }
            .padding(V2.Size.padVertical)
        } else {
            HStack(spacing: V2.Size.gapHorizontal) {
                WorkDialView(diameter: dial, vertical: false)
                TimerDialView(diameter: dial, vertical: false)
                ClockDialView(diameter: dial, vertical: false)
            }
            .padding(.horizontal, V2.Size.padHorizontalX)
            .padding(.vertical, V2.Size.padHorizontalY)
        }
    }
}

private struct V2ContextMenuContent: View {
    @ObservedObject private var s = ClockSettings.shared

    var body: some View {
        Button("Wyzeruj timer") { V2Action.resetTimer.post() }
        Divider()
        Button(s.verticalLayout ? "Układ poziomy" : "Układ pionowy") { V2Action.toggleLayout.post() }
        Button("Przenieś na inny ekran") { V2Action.switchScreen.post() }
        Button(s.verticalLayout ? "Przyklej do prawej" : "Przyklej do góry") { V2Action.center.post() }
        Button(s.isClickThrough ? "Wyłącz przenikanie" : "Przenikanie kliknięć") {
            V2Action.toggleClickThrough.post()
        }
        Button("Ustawienia…") { V2Action.settings.post() }
        Divider()
        Button(s.isCollapsed ? "Rozwiń zegar" : "Zwiń do kuli") {
            (s.isCollapsed ? V2Action.expand : V2Action.collapse).post()
        }
        Button("Zamknij aplikację") { V2Action.close.post() }
    }
}

// MARK: - Ring

struct V2Ring<Content: View>: View {
    let diameter: CGFloat
    let trackColor: Color
    let progress: Double?
    let progressColor: Color
    let dashed: Bool
    let holdProgress: CGFloat
    let content: Content

    init(diameter: CGFloat,
         trackColor: Color,
         progress: Double?,
         progressColor: Color,
         dashed: Bool,
         holdProgress: CGFloat,
         @ViewBuilder content: () -> Content) {
        self.diameter = diameter
        self.trackColor = trackColor
        self.progress = progress
        self.progressColor = progressColor
        self.dashed = dashed
        self.holdProgress = holdProgress
        self.content = content()
    }

    var body: some View {
        ZStack {
            if dashed {
                Circle()
                    .stroke(
                        trackColor,
                        style: StrokeStyle(lineWidth: V2.Size.ringWidth, dash: [3, 6])
                    )
            } else {
                Circle()
                    .stroke(trackColor, lineWidth: V2.Size.ringWidth)
            }

            if let progress, progress > 0.0001 {
                Circle()
                    .trim(from: 0, to: min(1, progress))
                    .stroke(
                        progressColor,
                        style: StrokeStyle(lineWidth: V2.Size.ringWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }

            if holdProgress > 0.0001 {
                Circle()
                    .trim(from: 0, to: min(1, holdProgress))
                    .stroke(
                        V2.Palette.digits.opacity(0.85),
                        style: StrokeStyle(lineWidth: V2.Size.ringWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }

            content
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Work dial

struct WorkDialView: View {
    let diameter: CGFloat
    let vertical: Bool
    @ObservedObject private var s = ClockSettings.shared
    @ObservedObject private var tc = TimeController.shared
    @State private var showStartEditor = false

    var body: some View {
        let minutes = s.workElapsedRoundedMinutes()
        let hours = minutes / 60
        let mins = minutes % 60
        let limit = max(1, s.dailyWorkLimitHours) * 3600
        let progress = Double(s.workElapsedSeconds()) / Double(limit)
        let paused = tc.isOnBreak
        let digitSize: CGFloat = vertical ? 21 : 27
        let labelSize: CGFloat = vertical ? 11 : 12

        V2Ring(
            diameter: diameter,
            trackColor: V2.Palette.ringTrack,
            progress: progress,
            progressColor: V2.Palette.progress,
            dashed: false,
            holdProgress: 0
        ) {
            VStack(spacing: 1) {
                HStack(alignment: .top, spacing: 2) {
                    Text(String(format: "%d:%02d", hours, mins))
                        .font(V2.digits(digitSize))
                        .tracking(V2.tracking(digitSize))
                        .foregroundStyle(V2.Palette.digits)
                    Text("h")
                        .font(.system(size: labelSize, weight: .regular))
                        .foregroundStyle(V2.Palette.secondary)
                        .padding(.top, vertical ? 1 : 2)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)

                if paused {
                    Text("pauza")
                        .font(.system(size: labelSize, weight: .regular))
                        .foregroundStyle(V2.Palette.secondary)
                } else {
                    Button {
                        showStartEditor = true
                    } label: {
                        Text(s.workStartClockString())
                            .font(.system(size: labelSize, weight: .regular))
                            .foregroundStyle(V2.Palette.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showStartEditor, arrowEdge: .bottom) {
                        StartTimeEditorView()
                    }
                }
            }
            .padding(.horizontal, 6)
        }
    }
}

// MARK: - Timer dial

struct TimerDialView: View {
    let diameter: CGFloat
    let vertical: Bool
    @ObservedObject private var s = ClockSettings.shared
    @ObservedObject private var tc = TimeController.shared
    @ObservedObject private var ui = V2UIState.shared

    private var isAlert: Bool { tc.timerState == .finished }
    private var isBreak: Bool { tc.isOnBreak }
    private var isReady: Bool { tc.timerState == .idle }

    private var remaining: TimeInterval {
        if isAlert {
            return max(0, TimeInterval(s.breakGraceMinutes * 60) - tc.timerOvertime)
        }
        return tc.timerRemaining
    }

    private var progress: Double? {
        if isReady { return nil }
        if isAlert {
            let total = max(1, Double(s.breakGraceMinutes * 60))
            return remaining / total
        }
        if isBreak {
            let total = max(1, Double(s.breakMinutes * 60))
            return remaining / total
        }
        let total = max(1, Double(s.workBeforeBreakMinutes * 60))
        return remaining / total
    }

    private var ringColor: Color {
        if isAlert { return V2.Palette.alert }
        if isBreak {
            return s.breakColorIsGreen ? V2.Palette.breakGreen : V2.Palette.breakYellow
        }
        return V2.Palette.progress
    }

    private var statusText: String {
        switch tc.timerState {
        case .idle:         return "kliknij, start"
        case .running:      return "praca"
        case .paused:       return "pauza"
        case .finished:     return "zrób przerwę"
        case .breakRunning, .breakPaused: return "przerwa"
        }
    }

    private var statusColor: Color {
        if isAlert { return V2.Palette.alertText }
        if isBreak {
            return s.breakColorIsGreen ? V2.Palette.breakText : V2.Palette.yellowText
        }
        if isReady { return V2.Palette.lilac }
        return V2.Palette.secondary
    }

    /// A 2.4 s sine wave gives the same gentle 1 → 0.6 → 1 pulse as the
    /// mock-up without a repeatForever animation that could survive a state
    /// change. TimeController publishes overtime every 0.1 s while alerting.
    private var alertPulseOpacity: Double {
        guard isAlert else { return 1 }
        let wave = (sin(Date().timeIntervalSinceReferenceDate * .pi / 1.2) + 1) / 2
        return 0.6 + 0.4 * wave
    }

    var body: some View {
        let digitSize: CGFloat = vertical ? 21 : 27
        let labelSize: CGFloat = vertical ? 11 : 12

        V2Ring(
            diameter: diameter,
            trackColor: isAlert ? V2.Palette.alertTrack : V2.Palette.ringTrack,
            progress: progress,
            progressColor: ringColor,
            dashed: isReady,
            holdProgress: isBreak ? ui.breakHoldProgress : 0
        ) {
            ZStack {
                if isAlert {
                    Circle().fill(V2.Palette.alertFill)
                }
                VStack(spacing: 1) {
                    Text(V2Format.mmss(remaining))
                        .font(V2.digits(digitSize))
                        .tracking(V2.tracking(digitSize))
                        .foregroundStyle(isAlert ? Color(hex: "E6D6DA") : V2.Palette.digits)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(statusText)
                        .font(.system(size: labelSize, weight: .regular))
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 6)
            }
        }
        .opacity(alertPulseOpacity)
        .contentShape(Circle())
        .onTapGesture { primaryAction() }
        .onLongPressGesture(minimumDuration: 1.0, maximumDistance: 12, pressing: { pressing in
            guard isBreak else { return }
            if pressing {
                ui.breakHoldProgress = 0
                withAnimation(.linear(duration: 1.0)) { ui.breakHoldProgress = 1 }
            } else {
                withAnimation(.easeOut(duration: 0.15)) { ui.breakHoldProgress = 0 }
            }
        }, perform: {
            guard isBreak else { return }
            ui.breakHoldProgress = 0
            tc.endBreakEarly()
        })
    }

    private func primaryAction() {
        switch tc.timerState {
        case .idle, .paused: tc.timerStart()
        case .running:       tc.timerPause()
        case .finished:      tc.breakStart()
        case .breakRunning, .breakPaused: break
        }
    }
}

// MARK: - Clock dial

struct ClockDialView: View {
    let diameter: CGFloat
    let vertical: Bool
    @ObservedObject private var ticker = V2ClockTicker.shared

    var body: some View {
        let now = ticker.now
        let digitSize: CGFloat = vertical ? 23 : 30
        let parts = V2Format.hm(now).split(separator: ":", omittingEmptySubsequences: false)
        let colonVisible = Calendar.current.component(.second, from: now) % 2 == 0
        V2Ring(
            diameter: diameter,
            trackColor: V2.Palette.ringTrack,
            progress: nil,
            progressColor: .clear,
            dashed: false,
            holdProgress: 0
        ) {
            HStack(spacing: 0) {
                Text(parts.first.map(String.init) ?? "--")
                    .font(V2.digits(digitSize))
                    .tracking(V2.tracking(digitSize))
                Text(":")
                    .font(V2.digits(digitSize))
                    .tracking(V2.tracking(digitSize))
                    .opacity(colonVisible ? 1 : 0.22)
                    .animation(.easeInOut(duration: 0.55), value: colonVisible)
                Text(parts.dropFirst().first.map(String.init) ?? "--")
                    .font(V2.digits(digitSize))
                    .tracking(V2.tracking(digitSize))
            }
                .foregroundStyle(V2.Palette.digits)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 4)
        }
    }
}

// MARK: - Start time editor

struct StartTimeEditorView: View {
    @ObservedObject private var s = ClockSettings.shared
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Czas pracy liczony od")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(V2.Palette.secondary)

            HStack(spacing: 8) {
                TextField("11:22", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(V2.Palette.digits)
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(Color.black.opacity(0.25))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(V2.Palette.ringTrack, lineWidth: 1)
                    )
                    .cornerRadius(8)
                    .frame(width: 96)

                Button("Ustaw") {
                    if let parts = V2Format.parseHM(text) {
                        s.setWorkStart(hour: parts.0, minute: parts.1)
                        dismiss()
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(hex: "DCE6F5"))
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color(hex: "24406B"))
                .cornerRadius(8)
            }

            Button("Od teraz") {
                s.startWorkTimeNow()
                dismiss()
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color(hex: "C2D0E6"))
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(hex: "2A4268"), lineWidth: 1)
            )
        }
        .padding(14)
        .frame(width: 240)
        .background(V2Material(material: .popover))
        .background(V2.Palette.popoverTint)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            text = s.workStartClockString()
        }
    }
}

// MARK: - Nebula orb

struct NebulaOrbView: View {
    @ObservedObject private var tc = TimeController.shared
    @ObservedObject private var s = ClockSettings.shared

    private struct OrbPalette {
        let core: Color
        let mid: Color
        let edge: Color
        let dark: Color
        let halo: Color
    }

    private var palette: OrbPalette {
        switch tc.timerState {
        case .running:
            return OrbPalette(
                core: rgb(168, 203, 234),
                mid: rgb(98, 152, 202),
                edge: rgb(42, 78, 124),
                dark: rgb(28, 50, 82),
                halo: rgb(196, 229, 252)
            )
        case .finished:
            return OrbPalette(
                core: rgb(236, 195, 204),
                mid: rgb(188, 96, 111),
                edge: rgb(89, 44, 55),
                dark: rgb(51, 21, 29),
                halo: rgb(249, 188, 197)
            )
        case .breakRunning, .breakPaused:
            if s.breakColorIsGreen {
                return OrbPalette(
                    core: rgb(203, 238, 224),
                    mid: rgb(86, 180, 133),
                    edge: rgb(32, 78, 56),
                    dark: rgb(15, 38, 27),
                    halo: rgb(171, 237, 205)
                )
            }
            return OrbPalette(
                core: rgb(246, 234, 198),
                mid: rgb(186, 159, 91),
                edge: rgb(78, 64, 30),
                dark: rgb(43, 35, 14),
                halo: rgb(244, 224, 166)
            )
        case .idle, .paused:
            return OrbPalette(
                core: rgb(163, 193, 222),
                mid: rgb(71, 105, 146),
                edge: rgb(28, 55, 88),
                dark: rgb(16, 32, 56),
                halo: rgb(143, 181, 221)
            )
        }
    }

    private var isStatic: Bool {
        tc.timerState == .idle || tc.timerState == .paused
    }

    private var period: Double {
        tc.timerState == .finished ? 2.6 : 5.2
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isStatic)) { timeline in
            let breath = breath(at: timeline.date)
            ZStack {
                Circle()
                    .fill(outerHaze)
                    .frame(width: V2.Size.orbWindow, height: V2.Size.orbWindow)
                    .blur(radius: 2.4)
                    .scaleEffect(0.95 + 0.08 * breath)
                    .opacity(0.40 + 0.42 * breath)

                Circle()
                    .fill(lightRing)
                    .frame(width: 72, height: 72)
                    .blur(radius: 4.5)
                    .scaleEffect(0.96 + 0.07 * breath)
                    .opacity(0.36 + 0.34 * breath)

                Circle()
                    .fill(orbGradient)
                    .frame(width: 58, height: 58)
                    .blur(radius: 2.6)

                Circle()
                    .fill(darkCloud)
                    .frame(width: 50, height: 50)
                    .blur(radius: 8)
                    .offset(x: 4, y: 7)
                    .opacity(isStatic ? 0.24 : 0.28 + 0.07 * breath)

                Circle()
                    .fill(innerGlow)
                    .frame(width: 36, height: 36)
                    .blur(radius: 5)
                    .scaleEffect(0.88 + 0.18 * breath)
                    .opacity(0.38 + 0.46 * breath)

                Circle()
                    .fill(softHighlight)
                    .frame(width: 22, height: 22)
                    .blur(radius: 6)
                    .offset(x: -6, y: -8)
                    .opacity(0.18 + 0.20 * breath)
            }
        }
        .frame(width: V2.Size.orbWindow, height: V2.Size.orbWindow)
    }

    private func breath(at date: Date) -> Double {
        guard !isStatic else { return 0.35 }
        let time = date.timeIntervalSinceReferenceDate
        return 0.5 - 0.5 * cos(2 * Double.pi * time / period)
    }

    private var outerHaze: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: Color.clear, location: 0.38),
                .init(color: palette.halo.opacity(0.10), location: 0.52),
                .init(color: palette.halo.opacity(0.36), location: 0.62),
                .init(color: Color.white.opacity(0.13), location: 0.74),
                .init(color: Color.clear, location: 0.93),
            ],
            center: .center,
            startRadius: 0,
            endRadius: 42
        )
    }

    private var lightRing: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: Color.clear, location: 0.46),
                .init(color: palette.halo.opacity(0.48), location: 0.60),
                .init(color: Color.white.opacity(0.20), location: 0.70),
                .init(color: Color.clear, location: 0.82),
            ],
            center: .center,
            startRadius: 0,
            endRadius: 36
        )
    }

    private var orbGradient: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: palette.core.opacity(0.92), location: 0.0),
                .init(color: palette.core, location: 0.16),
                .init(color: palette.mid, location: 0.42),
                .init(color: palette.edge, location: 0.64),
                .init(color: palette.dark, location: 0.78),
                .init(color: palette.dark.opacity(0.64), location: 0.86),
                .init(color: palette.halo.opacity(0.22), location: 0.94),
                .init(color: Color.clear, location: 1.0),
            ],
            center: UnitPoint(x: 0.42, y: 0.38),
            startRadius: 0,
            endRadius: 30
        )
    }

    private var darkCloud: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: palette.dark.opacity(0.34), location: 0.0),
                .init(color: palette.edge.opacity(0.16), location: 0.45),
                .init(color: Color.clear, location: 1.0),
            ],
            center: UnitPoint(x: 0.60, y: 0.58),
            startRadius: 0,
            endRadius: 25
        )
    }

    private var innerGlow: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: palette.core.opacity(0.82), location: 0.0),
                .init(color: palette.halo.opacity(0.28), location: 0.52),
                .init(color: Color.clear, location: 1.0),
            ],
            center: UnitPoint(x: 0.42, y: 0.38),
            startRadius: 0,
            endRadius: 18
        )
    }

    private var softHighlight: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: Color.white.opacity(0.32), location: 0.0),
                .init(color: Color.white.opacity(0.10), location: 0.42),
                .init(color: Color.clear, location: 1.0),
            ],
            center: .center,
            startRadius: 0,
            endRadius: 11
        )
    }

    private func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color {
        Color(red: r/255, green: g/255, blue: b/255)
    }
}

// MARK: - Control bar

struct V2ControlBarView: View {
    let vertical: Bool
    @ObservedObject private var s = ClockSettings.shared

    var body: some View {
        Group {
            if vertical {
                VStack(spacing: 2) { items }
            } else {
                HStack(spacing: 2) { items }
            }
        }
        .padding(4)
        .frame(
            width: vertical ? V2.Size.barVertical.width : nil,
            height: vertical ? V2.Size.barVertical.height : nil
        )
        .background(
            ZStack {
                V2Material(material: .hudWindow)
                V2.Palette.barTint
            }
            .clipShape(Capsule())
        )
        .overlay(Capsule().strokeBorder(V2.Palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private var items: some View {
        barButton("arrow.counterclockwise", "Wyzeruj timer") { .resetTimer }
        separator
        barButton(s.verticalLayout ? "rectangle.split.2x1" : "rectangle.split.1x2", "Układ") { .toggleLayout }
        barButton("display.2", "Ekran") { .switchScreen }
        barButton(s.verticalLayout ? "arrow.right.to.line" : "arrow.up.to.line", "Krawędź") { .center }
        barButton("cursorarrow.rays", "Przenikanie · ⌥⌘P") { .toggleClickThrough }
        barButton("slider.horizontal.3", "Ustawienia") { .settings }
        separator
        barButton("circle.dashed", "Zwiń do kuli") { .collapse }
        barButton("xmark", "Zamknij") { .close }
    }

    private var separator: some View {
        Group {
            if vertical {
                Rectangle().fill(V2.Palette.ringTrack).frame(width: 20, height: 1).padding(.vertical, 3)
            } else {
                Rectangle().fill(V2.Palette.ringTrack).frame(width: 1, height: 20).padding(.horizontal, 5)
            }
        }
    }

    private func barButton(_ symbol: String, _ help: String, action: @escaping () -> V2Action) -> some View {
        V2BarButton(symbol: symbol, help: help, compact: vertical, action: action)
    }
}

private struct V2BarButton: View {
    let symbol: String
    let help: String
    let compact: Bool
    let action: () -> V2Action
    @State private var hovering = false

    var body: some View {
        Button {
            action().post()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: compact ? 17 : 18, weight: .regular))
                .foregroundStyle(V2.Palette.icon)
                .frame(width: compact ? 32 : 36, height: compact ? 32 : 36)
                .background(
                    Circle().fill(
                        Color.white.opacity(hovering ? 0.08 : 0.001)
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

extension V2Action {
    func post() {
        NotificationCenter.default.post(name: .v2Action, object: rawValue)
    }
}

// MARK: - Formatting

enum V2Format {
    static func mmss(_ value: TimeInterval) -> String {
        let total = Int(ceil(max(0, value)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static let hmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static func hm(_ date: Date) -> String { hmFormatter.string(from: date) }

    static func parseHM(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: ":")
        guard parts.count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return (h, m)
    }
}
