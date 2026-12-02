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
    @Published private(set) var suppressesHoverBar = false
    private var popoverDepth = 0

    func beginPopover() {
        popoverDepth += 1
        suppressesHoverBar = true
    }

    func endPopover() {
        popoverDepth = max(0, popoverDepth - 1)
        suppressesHoverBar = popoverDepth > 0
    }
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
    @State private var showReset = false

    private var isAlert: Bool { tc.timerState == .finished }
    private var isBreak: Bool { tc.isOnBreak }
    private var isReady: Bool { tc.timerState == .idle }

    private var displayedTime: TimeInterval {
        if isAlert {
            return max(0, tc.timerOvertime)
        }
        return tc.timerRemaining
    }

    private var progress: Double? {
        if isReady { return nil }
        if isAlert {
            let total = max(1, Double(s.breakGraceMinutes * 60))
            return min(1, displayedTime / total)
        }
        if isBreak {
            let total = max(1, Double(s.breakMinutes * 60))
            return displayedTime / total
        }
        let total = max(1, Double(s.workBeforeBreakMinutes * 60))
        return displayedTime / total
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

    private var timerGesture: some Gesture {
        TapGesture(count: 2)
            .onEnded { showReset = true }
            .exclusively(
                before: TapGesture(count: 1)
                    .onEnded { primaryAction() }
            )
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
                    Text(V2Format.mmss(displayedTime))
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
        .gesture(timerGesture)
        .popover(isPresented: $showReset, arrowEdge: .bottom) {
            TimerResetView()
        }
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

private struct TimerResetView: View {
    @ObservedObject private var s = ClockSettings.shared
    @ObservedObject private var tc = TimeController.shared
    @Environment(\.dismiss) private var dismiss

    private var duration: TimeInterval {
        TimeInterval(max(1, s.workBeforeBreakMinutes) * 60)
    }

    private var durationText: String {
        V2Format.mmss(duration)
    }

    private var explanation: String {
        if tc.isOnBreak {
            return "Zakończy przerwę i ustawi pełny czas pracy."
        }
        if tc.timerState == .finished {
            return "Wróci do pracy z pełnym czasem, bez zaczynania przerwy."
        }
        return "Przywróci pełny czas pracy i zatrzyma bieżące odliczanie."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Reset timera")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(V2.Palette.secondary)

            Text(explanation)
                .font(.system(size: 11))
                .foregroundStyle(V2.Palette.secondary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)

            Button {
                tc.timerReset()
                dismiss()
            } label: {
                Text("Ustaw \(durationText)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(hex: "DCE6F5"))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color(hex: "24406B"))
                    .cornerRadius(8)
            }
            .buttonStyle(.plain)

            Button {
                tc.timerReset()
                tc.timerStart()
                dismiss()
            } label: {
                Text("Ustaw \(durationText) i startuj")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(hex: "C2D0E6"))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(hex: "2A4268"), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 240)
        .background(V2Material(material: .popover))
        .background(V2.Palette.popoverTint)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            V2UIState.shared.beginPopover()
        }
        .onDisappear {
            V2UIState.shared.endPopover()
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
            V2UIState.shared.beginPopover()
        }
        .onDisappear {
            V2UIState.shared.endPopover()
        }
    }
}

// MARK: - Nebula orb

private struct NebulaBlob: Shape {
    var phase: Double
    var irregularity: Double
    var lobes: Int = 14

    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let count = max(8, lobes)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let base = min(rect.width, rect.height) * 0.5 * 0.94
        var points: [CGPoint] = []
        points.reserveCapacity(count)

        for index in 0..<count {
            let angle = Double(index) / Double(count) * 2 * Double.pi
            let shape = sin(3 * angle + phase) * 0.65
                + sin(5 * angle - phase * 1.35) * 0.25
                + cos(7 * angle + phase * 0.7) * 0.10
            let radius = base * (1 + CGFloat(irregularity) * CGFloat(shape))
            points.append(
                CGPoint(
                    x: center.x + radius * CGFloat(cos(angle)),
                    y: center.y + radius * CGFloat(sin(angle))
                )
            )
        }

        func midpoint(_ first: CGPoint, _ second: CGPoint) -> CGPoint {
            CGPoint(x: (first.x + second.x) * 0.5, y: (first.y + second.y) * 0.5)
        }

        var path = Path()
        path.move(to: midpoint(points[count - 1], points[0]))
        for index in 0..<count {
            let current = points[index]
            let next = points[(index + 1) % count]
            path.addQuadCurve(to: midpoint(current, next), control: current)
        }
        path.closeSubpath()
        return path
    }
}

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

    private struct OrbMotion {
        let breath: Double
        let swayX: Double
        let swayY: Double
        let wobble: Double
        let shapePhase: Double
    }

    private var palette: OrbPalette {
        switch tc.timerState {
        case .running:
            return OrbPalette(
                core: rgb(132, 196, 255),
                mid: rgb(35, 124, 235),
                edge: rgb(20, 75, 154),
                dark: rgb(10, 43, 95),
                halo: rgb(105, 200, 255)
            )
        case .finished:
            return OrbPalette(
                core: rgb(255, 170, 182),
                mid: rgb(239, 77, 104),
                edge: rgb(151, 33, 55),
                dark: rgb(86, 19, 35),
                halo: rgb(255, 150, 170)
            )
        case .breakRunning, .breakPaused:
            if s.breakColorIsGreen {
                return OrbPalette(
                    core: rgb(162, 249, 203),
                    mid: rgb(42, 202, 119),
                    edge: rgb(20, 108, 63),
                    dark: rgb(9, 57, 34),
                    halo: rgb(112, 250, 177)
                )
            }
            return OrbPalette(
                core: rgb(255, 229, 135),
                mid: rgb(219, 173, 51),
                edge: rgb(116, 81, 18),
                dark: rgb(65, 44, 7),
                halo: rgb(255, 226, 125)
            )
        case .idle, .paused:
            return OrbPalette(
                core: rgb(160, 199, 236),
                mid: rgb(63, 104, 160),
                edge: rgb(23, 58, 102),
                dark: rgb(12, 36, 72),
                halo: rgb(128, 182, 238)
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
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: isStatic)) { timeline in
            let motion = motion(at: timeline.date)
            ZStack {
                NebulaBlob(
                    phase: motion.shapePhase * 0.45,
                    irregularity: 0.10
                )
                    .fill(outerHaze)
                    .frame(width: 80, height: 78)
                    .blur(radius: 7)
                    .scaleEffect(
                        x: 0.94 + 0.14 * motion.breath + 0.06 * motion.swayX,
                        y: 0.94 + 0.13 * motion.breath - 0.05 * motion.swayY
                    )
                    .rotationEffect(.degrees(3.2 * motion.wobble))
                    .opacity(0.36 + 0.46 * motion.breath)

                NebulaBlob(
                    phase: motion.shapePhase * 0.72 + 1.2,
                    irregularity: 0.085
                )
                    .fill(haloMist)
                    .frame(width: 70, height: 68)
                    .blur(radius: 6)
                    .scaleEffect(
                        x: 0.95 + 0.11 * motion.breath + 0.04 * motion.swayY,
                        y: 0.95 + 0.10 * motion.breath - 0.04 * motion.swayX
                    )
                    .rotationEffect(.degrees(-2.2 * motion.wobble))
                    .opacity(0.26 + 0.36 * motion.breath)

                Ellipse()
                    .fill(lightWisp)
                    .frame(width: 46, height: 38)
                    .blur(radius: 10)
                    .offset(
                        x: 5.5 * motion.swayX + 1.5 * motion.wobble,
                        y: -4.5 * motion.swayY - 1.0 * motion.wobble
                    )
                    .scaleEffect(
                        x: 0.94 + 0.12 * motion.wobble,
                        y: 0.93 + 0.10 * motion.breath
                    )
                    .rotationEffect(.degrees(4.0 * motion.wobble))
                    .opacity(0.14 + 0.18 * motion.breath)

                NebulaBlob(
                    phase: motion.shapePhase * 0.95 + 0.4,
                    irregularity: 0.055
                )
                    .fill(orbGradient)
                    .frame(width: 58, height: 55)
                    .blur(radius: 3.2)
                    .scaleEffect(
                        x: 0.97 + 0.09 * motion.breath + 0.045 * motion.swayX,
                        y: 0.97 + 0.08 * motion.breath - 0.040 * motion.swayY
                    )
                    .rotationEffect(.degrees(2.4 * motion.wobble))

                NebulaBlob(
                    phase: -motion.shapePhase * 0.62 + 2.0,
                    irregularity: 0.12
                )
                    .fill(darkCloud)
                    .frame(width: 46, height: 42)
                    .blur(radius: 9.5)
                    .offset(
                        x: 3.2 + 2.2 * motion.swayX,
                        y: 4.2 + 1.8 * motion.swayY
                    )
                    .scaleEffect(
                        x: 1.0 + 0.06 * motion.wobble,
                        y: 1.0 - 0.04 * motion.wobble
                    )
                    .rotationEffect(.degrees(-3.5 * motion.wobble))
                    .opacity(isStatic ? 0.18 : 0.18 + 0.06 * motion.breath)

                NebulaBlob(
                    phase: motion.shapePhase * 0.6 + 3.0,
                    irregularity: 0.10
                )
                    .fill(innerGlow)
                    .frame(width: 38, height: 34)
                    .blur(radius: 6)
                    .scaleEffect(
                        x: 0.82 + 0.24 * motion.breath + 0.05 * motion.swayY,
                        y: 0.82 + 0.22 * motion.breath - 0.05 * motion.swayX
                    )
                    .offset(
                        x: -1.6 * motion.swayY,
                        y: -1.6 * motion.swayX
                    )
                    .rotationEffect(.degrees(4.5 * motion.wobble))
                    .opacity(0.30 + 0.58 * motion.breath)

                Circle()
                    .fill(softHighlight)
                    .frame(width: 22, height: 22)
                    .blur(radius: 6)
                    .offset(
                        x: -6.0 + 1.5 * motion.swayX,
                        y: -8.0 + 1.5 * motion.swayY
                    )
                    .opacity(0.14 + 0.24 * motion.breath)
            }
        }
        .frame(width: V2.Size.orbWindow, height: V2.Size.orbWindow)
    }

    private func motion(at date: Date) -> OrbMotion {
        guard !isStatic else {
            return OrbMotion(
                breath: 0.34,
                swayX: 0.12,
                swayY: -0.08,
                wobble: 0.10,
                shapePhase: 0.8
            )
        }
        let time = date.timeIntervalSinceReferenceDate
        let breath = 0.5 - 0.5 * cos(2 * Double.pi * time / period)
        let shapePhase = sin(2 * Double.pi * time / 9.3) * 0.55
            + cos(2 * Double.pi * time / 14.7) * 0.20
        return OrbMotion(
            breath: breath,
            swayX: sin(2 * Double.pi * time / 8.1),
            swayY: cos(2 * Double.pi * time / 10.7),
            wobble: sin(2 * Double.pi * time / 6.4),
            shapePhase: shapePhase
        )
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

    private var haloMist: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: Color.clear, location: 0.38),
                .init(color: palette.halo.opacity(0.18), location: 0.56),
                .init(color: palette.halo.opacity(0.34), location: 0.72),
                .init(color: Color.white.opacity(0.12), location: 0.84),
                .init(color: Color.clear, location: 1.0),
            ],
            center: .center,
            startRadius: 0,
            endRadius: 35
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

    private var lightWisp: RadialGradient {
        RadialGradient(
            stops: [
                .init(color: palette.halo.opacity(0.18), location: 0.0),
                .init(color: palette.mid.opacity(0.08), location: 0.54),
                .init(color: Color.clear, location: 1.0),
            ],
            center: UnitPoint(x: 0.58, y: 0.44),
            startRadius: 0,
            endRadius: 24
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
