import SwiftUI

/// The main screen, after the Peak Face design: a 400–620° dial with the target
/// temperature in the middle and Heat underneath. Turning the Digital Crown changes the target in 5° steps; a
/// second after you stop, the target is saved on the Peak, so its own button heats to it too.
/// Tap the session length under the temperature for presets and steppers.
struct PeakDialView: View {
    @ObservedObject var link: PeakLink
    @Binding var showLights: Bool
    @Binding var showPeak: Bool
    @Binding var showHeat: Bool

    @AppStorage(HeatSettings.tempKey) private var targetF = 495
    @AppStorage(HeatSettings.secondsKey) private var targetSeconds = 50
    @State private var crown = 495.0
    @State private var crownReady = false
    @State private var adjusting = false
    @State private var settle: Task<Void, Never>?
    @State private var starting = false

    private let accent = HeatSettings.accent
    private let cooling = Color(red: 0x26 / 255, green: 0xD7 / 255, blue: 0xEE / 255)

    var body: some View {
        Group {
            if link.stage == .unlocked {
                face
            } else {
                connecting
            }
        }
        .toolbar {
            // Lights across from the battery at the top, so the wide Heat button has the bottom to itself.
            ToolbarItem(placement: .topBarTrailing) {
                Button { showLights = true } label: { lightsLabel }
                    .accessibilityLabel("Lights")
            }
            ToolbarItem(placement: .topBarLeading) {
                Button { showPeak = true } label: { batteryLabel }
                    .accessibilityLabel(link.battery.map { "Peak battery \($0) percent. Peak details." } ?? "Peak details")
            }
        }
        .onChange(of: link.profileTargetF) { _, value in
            // What the Peak reports wins, unless you are turning the crown right now.
            guard let value, !adjusting, value != targetF else { return }
            targetF = value
            crown = Double(value)
        }
        .onChange(of: link.profileSeconds) { _, value in
            guard let value, value != targetSeconds else { return }
            targetSeconds = value
        }
    }

    // MARK: Connected

    private var face: some View {
        GeometryReader { geo in
            let d = min(geo.size.width - 10, geo.size.height * 0.80)
            VStack(spacing: 0) {
                ZStack {
                    Dial(fraction: fraction, cooling: link.heatState == 9, bright: adjusting)
                    centre(d)
                }
                .frame(width: d, height: d)

                heatButton
                    .frame(width: geo.size.width - 8)
                    .offset(y: -d * 0.12)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .focusable(true)
        .digitalCrownRotation($crown, from: Double(HeatSettings.tempRange.lowerBound),
                              through: Double(HeatSettings.tempRange.upperBound), by: 5,
                              sensitivity: .medium, isContinuous: false, isHapticFeedbackEnabled: true)
        .onChange(of: crown) { _, value in
            guard crownReady else { return }
            turned(to: value)
        }
        .onAppear {
            crown = Double(targetF)
            DispatchQueue.main.async { crownReady = true }
        }
    }

    private func centre(_ d: CGFloat) -> some View {
        VStack(spacing: 1) {
            Text(lineA.text)
                .font(.system(size: 11, weight: .semibold))
                .tracking(1.1)
                .textCase(.uppercase)
                .foregroundStyle(lineA.color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: d * 0.62)

            Text("\(targetF)°")
                .font(.system(size: d * 0.27, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(adjusting ? Gauge.zone(targetF) : .white)
                .contentTransition(.numericText(value: Double(targetF)))
                .animation(.snappy(duration: 0.15), value: targetF)
                .accessibilityLabel("Target \(targetF) degrees. Turn the crown to change it.")

            Button { showHeat = true } label: {
                HStack(spacing: 3) {
                    Text("\(targetSeconds) s").monospacedDigit()
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Session \(targetSeconds) seconds. Presets and session length.")
        }
        .offset(y: -d * 0.02)
    }

    private var heatButton: some View {
        Button(action: heat) {
            Text(starting ? "Starting…" : "Heat")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(Capsule().fill(LinearGradient(colors: [Gauge.zone(targetF).opacity(0.42), Gauge.zone(targetF).opacity(0.16)],
                                                          startPoint: .top, endPoint: .bottom)))
                .overlay(Capsule().strokeBorder(Gauge.zone(targetF).opacity(starting ? 0.35 : 0.85), lineWidth: 1.2))
                .shadow(color: Gauge.zone(targetF).opacity(starting ? 0.15 : 0.45), radius: 6)
        }
        .buttonStyle(.plain)
        .disabled(starting)
        .accessibilityLabel(starting ? "Starting heat" : "Heat to \(targetF) degrees for \(targetSeconds) seconds")
    }

    private var fraction: Double {
        Double(targetF - HeatSettings.tempRange.lowerBound) / Double(HeatSettings.tempRange.count - 1)
    }

    private var lineA: (text: String, color: Color) {
        if adjusting { return ("Set temp", Gauge.zone(targetF)) }
        if starting { return ("Starting heat", .orange) }
        if let b = link.battery, b <= 10 { return ("Peak battery \(b)%", .red) }
        if link.heatState == 9 { return ("Cooling · \(link.chamberF.map { "\($0)°" } ?? "")", cooling) }
        return (HeatSettings.label(tempF: targetF, seconds: targetSeconds), Gauge.zone(targetF))
    }

    private func turned(to value: Double) {
        let t = min(HeatSettings.tempRange.upperBound, max(HeatSettings.tempRange.lowerBound, Int((value / 5).rounded()) * 5))
        guard t != targetF else { return }
        targetF = t
        adjusting = true
        settle?.cancel()
        settle = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            link.setProfile(tempF: targetF, seconds: targetSeconds)
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            adjusting = false
        }
    }

    private func heat() {
        settle?.cancel()
        adjusting = false
        starting = true
        link.heat(tempF: targetF, seconds: targetSeconds)
        // The session screen takes over once the Peak says it is heating; this only matters if it refuses.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            starting = false
        }
    }

    // MARK: Not connected

    private var connecting: some View {
        ScrollView {
            VStack(spacing: 8) {
                if link.isBusy {
                    ProgressView().padding(.top, 4)
                } else {
                    Image(systemName: "flame")
                        .font(.system(size: 30))
                        .foregroundStyle(accent)
                        .padding(.top, 4)
                }
                Text(link.headline)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if !link.hint.isEmpty {
                    Text(link.hint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if link.isBusy {
                    Button("Cancel") { link.disconnect() }
                } else {
                    Button(link.stage == .idle ? "Find Peak" : "Try again") { link.start() }
                        .tint(accent)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Toolbar

    private var batteryLabel: some View {
        let b = link.battery
        let symbol: String = {
            guard let b else { return "battery.0" }
            switch b {
            case ..<13: return "battery.0"
            case ..<38: return "battery.25"
            case ..<63: return "battery.50"
            case ..<88: return "battery.75"
            default: return "battery.100"
            }
        }()
        return VStack(spacing: 0) {
            Image(systemName: symbol).font(.system(size: 12))
            Text(b.map { "\($0)" } ?? "–").font(.system(size: 10, weight: .semibold)).monospacedDigit()
        }
        .foregroundStyle(b.map { $0 <= 10 } == true ? Color.red : Color.white)
    }

    private var lightsLabel: some View {
        Group {
            if link.lightsOff == true {
                Image(systemName: "moon.fill").foregroundStyle(.secondary)
            } else {
                let c = link.lightRGB
                Circle()
                    .fill(Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255))
                    .frame(width: 16, height: 16)
            }
        }
    }
}

/// The colours of the gauge look (Higgsfield concept 2). The scale runs green at the lower temperatures,
/// amber in the middle and red at the top; the bead, label, glow and Heat button take the colour of the
/// zone the target is in. The colours only say cooler or hotter; no temperature is labelled safe.
enum Gauge {
    static let green = Color(red: 0x2F / 255, green: 0xE0 / 255, blue: 0x8A / 255)
    static let amber = Color(red: 1.00, green: 0.74, blue: 0.42)
    static let ember = Color(red: 1.00, green: 0.52, blue: 0.16)
    static let red = Color(red: 1.00, green: 0.25, blue: 0.14)
    static let cool = Color(red: 0x26 / 255, green: 0xD7 / 255, blue: 0xEE / 255)
    /// Green up to 480°F, amber by about 530°F, red from about 580°F (fractions of the 400–620°F scale).
    static let heat = Gradient(stops: [.init(color: green, location: 0), .init(color: green, location: 0.36),
                                       .init(color: amber, location: 0.59), .init(color: ember, location: 0.70),
                                       .init(color: red, location: 0.82), .init(color: red, location: 1)])

    /// The colour of the zone a target temperature is in.
    static func zone(_ fahrenheit: Int) -> Color {
        switch fahrenheit {
        case ..<485: return green
        case ..<545: return ember
        default: return red
        }
    }
    static let cooling = Gradient(colors: [Color(red: 0.62, green: 0.94, blue: 1.0), cool])
}

/// The 270° gauge from 400° (bottom left) round to 620° (bottom right): the whole scale glows faintly in
/// heat colours, the part up to the target glows fully, notches cut across it every 10°, and a bright bead
/// sits on the target.
private struct Dial: View {
    let fraction: Double
    let cooling: Bool
    let bright: Bool

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let line = max(7, size * 0.075)
            let r = (size - line) / 2 - 2
            let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let f = min(1, max(0, fraction))
            let paint = AngularGradient(gradient: cooling ? Gauge.cooling : Gauge.heat, center: .center,
                                        startAngle: .degrees(135), endAngle: .degrees(405))
            let glow = cooling ? Gauge.cool : Gauge.zone(400 + Int((f * 220).rounded()))
            ZStack {
                arc(to: 1, r: r).stroke(paint, style: StrokeStyle(lineWidth: line, lineCap: .round)).opacity(0.24)
                arc(to: f, r: r).stroke(paint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .shadow(color: glow.opacity(bright ? 0.9 : 0.55), radius: bright ? 7 : 4)
                Path { p in
                    for t in stride(from: 410, through: 610, by: 10) {
                        let a = Self.angle((Double(t) - 400) / 220)
                        p.move(to: point(c, r - line * 0.5, a))
                        p.addLine(to: point(c, r + line * 0.5, a))
                    }
                }
                .stroke(Color.black.opacity(0.6), style: StrokeStyle(lineWidth: 1.3))
                Circle()
                    .fill(RadialGradient(colors: [.white, glow], center: .center, startRadius: 0, endRadius: line))
                    .overlay(Circle().stroke(glow, lineWidth: line * 0.25))
                    .frame(width: line * 1.7, height: line * 1.7)
                    .shadow(color: glow.opacity(0.9), radius: 6)
                    .position(point(c, r, Self.angle(f)))
            }
            .animation(.snappy(duration: 0.15), value: f)
        }
        .accessibilityHidden(true)
    }

    private func arc(to f: Double, r: CGFloat) -> some Shape {
        ArcShape(radius: r, fraction: f)
    }

    private static func angle(_ f: Double) -> Double { (135 + 270 * f) * .pi / 180 }

    private func point(_ c: CGPoint, _ radius: CGFloat, _ a: Double) -> CGPoint {
        CGPoint(x: c.x + radius * cos(a), y: c.y + radius * sin(a))
    }
}

/// An arc of the gauge, from 135° clockwise through `fraction` of 270°.
private struct ArcShape: Shape {
    let radius: CGFloat
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard fraction > 0.001 else { return p }
        p.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: radius,
                 startAngle: .degrees(135), endAngle: .degrees(135 + 270 * fraction), clockwise: false)
        return p
    }
}

extension PeakLink {
    var isBusy: Bool {
        switch stage {
        case .waitingForBluetooth, .scanning, .connecting, .discovering, .unlocking: return true
        default: return false
        }
    }
}
