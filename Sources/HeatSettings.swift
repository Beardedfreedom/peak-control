import SwiftUI

/// The temperature and session length the watch heats to, kept between launches. The face's
/// crown and the Heat screen both change these; the Peak gets them a moment later.
enum HeatSettings {
    static let tempKey = "targetF"
    static let secondsKey = "targetSeconds"
    static let tempRange = 400...620       // what the Peak Pro accepts, °F
    static let secondsRange = 15...180     // what the Peak Pro accepts, seconds
    static let accent = Color(red: 0x2F / 255, green: 0xE0 / 255, blue: 0x8A / 255)

    struct Preset: Identifiable {
        let name: String
        let tempF: Int
        let seconds: Int
        var id: String { name }
    }

    // The four from the Peak Face design.
    static let presets = [
        Preset(name: "Terp", tempF: 475, seconds: 45),
        Preset(name: "Daily", tempF: 495, seconds: 50),
        Preset(name: "Cloud", tempF: 525, seconds: 55),
        Preset(name: "Peak", tempF: 555, seconds: 60),
    ]

    static func label(tempF: Int, seconds: Int) -> String {
        presets.first { $0.tempF == tempF && $0.seconds == seconds }?.name ?? "Custom"
    }

    /// Teal at 400°, amber at 510°, orange at 620°: the colour the dial takes while heating.
    static func heatColor(_ tempF: Int) -> Color {
        let x = Double(min(620, max(400, tempF)))
        let (a, b): ((Double, Double, Double, Double), (Double, Double, Double, Double)) = x <= 510
            ? ((400, 47, 224, 138), (510, 255, 176, 32))
            : ((510, 255, 176, 32), (620, 255, 122, 47))
        let k = (x - a.0) / (b.0 - a.0)
        return Color(red: (a.1 + (b.1 - a.1) * k) / 255, green: (a.2 + (b.2 - a.2) * k) / 255, blue: (a.3 + (b.3 - a.3) * k) / 255)
    }
}

/// Presets plus steppers for temperature and session length. Changes reach the Peak when you
/// pick a preset or leave this screen.
struct HeatSettingsView: View {
    @ObservedObject var link: PeakLink
    @AppStorage(HeatSettings.tempKey) private var targetF = 495
    @AppStorage(HeatSettings.secondsKey) private var targetSeconds = 50
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                header("Presets")
                ForEach(HeatSettings.presets) { preset in
                    let chosen = preset.tempF == targetF && preset.seconds == targetSeconds
                    Button {
                        targetF = preset.tempF
                        targetSeconds = preset.seconds
                        dismiss()
                    } label: {
                        HStack {
                            Text(preset.name).font(.system(size: 16, weight: .semibold))
                            Spacer()
                            Text("\(preset.tempF)° · \(preset.seconds) s")
                                .font(.system(size: 15))
                                .monospacedDigit()
                                .foregroundStyle(chosen ? HeatSettings.accent : .secondary)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(chosen ? 0.16 : 0.09)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }

                header("Temperature")
                stepper("\(targetF)°", value: $targetF, range: HeatSettings.tempRange, unit: "degrees")
                header("Session length")
                stepper("\(targetSeconds) s", value: $targetSeconds, range: HeatSettings.secondsRange, unit: "seconds")
            }
        }
        .navigationTitle("Heat")
        .onDisappear {
            if link.profileTargetF != targetF || link.profileSeconds != targetSeconds {
                link.setProfile(tempF: targetF, seconds: targetSeconds)
            }
        }
    }

    private func header(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 6)
            .padding(.leading, 4)
    }

    /// − value +, 5 at a time. The system Stepper wraps a three-digit value onto two lines here.
    private func stepper(_ text: String, value: Binding<Int>, range: ClosedRange<Int>, unit: String) -> some View {
        HStack {
            stepButton("minus", enabled: value.wrappedValue > range.lowerBound) {
                value.wrappedValue = max(range.lowerBound, value.wrappedValue - 5)
            }
            .accessibilityLabel("5 \(unit) less")
            Spacer(minLength: 4)
            Text(text)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText(value: Double(value.wrappedValue)))
                .animation(.snappy(duration: 0.15), value: value.wrappedValue)
            Spacer(minLength: 4)
            stepButton("plus", enabled: value.wrappedValue < range.upperBound) {
                value.wrappedValue = min(range.upperBound, value.wrappedValue + 5)
            }
            .accessibilityLabel("5 \(unit) more")
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.09)))
    }

    private func stepButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(enabled ? Color.white : Color.white.opacity(0.3))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
