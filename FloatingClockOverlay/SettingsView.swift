import SwiftUI

struct SettingsView: View {
    @ObservedObject private var s = ClockSettings.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section("Praca") {
                    stepper("Dzienny limit", value: $s.dailyWorkLimitHours, range: 1...16, unit: "h")
                    stepper("Czas do przerwy", value: $s.workBeforeBreakMinutes, range: 5...180, unit: "min")
                    stepper("Okno na przerwę", value: $s.breakGraceMinutes, range: 5...60, unit: "min")
                    stepper("Długość przerwy", value: $s.breakMinutes, range: 1...60, unit: "min")
                }

                section("Start pracy") {
                    Toggle("Ręcznie ustawiona godzina startu", isOn: $s.workStartManual)
                        .toggleStyle(.switch)
                    if s.workStartManual {
                        stepper("Godzina", value: $s.workStartHour, range: 0...23, unit: "h")
                        stepper("Minuty", value: $s.workStartMinute, range: 0...59, unit: "min")
                    } else {
                        Text("Automatycznie: pierwsze wybudzenie komputera danego dnia.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                section("Przerwa") {
                    Picker("Kolor", selection: $s.breakColorIsGreen) {
                        Text("Zieleń").tag(true)
                        Text("Żółć").tag(false)
                    }
                    .pickerStyle(.segmented)
                }

                section("Dźwięk") {
                    Toggle("Gong", isOn: $s.gongEnabled)
                        .toggleStyle(.switch)
                    HStack {
                        Text("Głośność")
                        Slider(value: $s.gongVolume, in: 0...1)
                        Text("\(Int(s.gongVolume * 100))%")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                    Button("Odtwórz próbkę") {
                        GentleGong.shared.play()
                    }
                    .disabled(!s.gongEnabled)
                    Toggle("Gong na koniec przerwy", isOn: $s.breakEndSoundEnabled)
                        .toggleStyle(.switch)
                        .disabled(!s.gongEnabled)
                }

                section("Okno") {
                    Toggle("Uruchamiaj przy logowaniu", isOn: Binding(
                        get: { s.launchAtLogin },
                        set: { s.launchAtLogin = $0; s.applyLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)

                    Text("Skrót przenikania kliknięć: ⌥⌘P")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Spacer()
                    Button("Zamknij aplikację") {
                        NotificationCenter.default.post(name: .quitApp, object: nil)
                    }
                }

                Text(versionString)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(24)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func stepper(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, unit: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(value.wrappedValue) \(unit)")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            Stepper("", value: value, in: range)
                .labelsHidden()
        }
    }

    private var versionString: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "Floating Clock Overlay v\(v) (\(b))"
    }
}
