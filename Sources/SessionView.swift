import SwiftUI

/// Shown for as long as the Peak is heating or in its session, however the session was
/// started (watch, knob, e-reader, phone or the Peak's own button).
struct SessionView: View {
    @ObservedObject var link: PeakLink

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let heating = link.heatState == 7
            let left = link.remaining(at: context.date)
            let color = ringColor(heating: heating)
            GeometryReader { geo in
                let d = min(geo.size.width - 24, geo.size.height * 0.68)
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .stroke(color.opacity(0.18), lineWidth: 10)
                        Circle()
                            .trim(from: 0, to: link.sessionProgress(at: context.date))
                            .stroke(color, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .shadow(color: color.opacity(0.7), radius: 6)
                            .animation(.linear(duration: 0.25), value: link.sessionProgress(at: context.date))
                        VStack(spacing: 2) {
                            Text(heating ? temperature(link.chamberF) : clock(left))
                                .font(.system(size: d * 0.27, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                            Text(caption(heating: heating))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .frame(width: d, height: d)

                    Button { link.stopHeat() } label: {
                        Text("Stop")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Capsule().fill(Color(red: 1.0, green: 0.40, blue: 0.13)))
                            .shadow(color: Color(red: 1.0, green: 0.40, blue: 0.13).opacity(0.4), radius: 6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Turns the Peak's heater off.")
                    .frame(width: geo.size.width - 8)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func ringColor(heating: Bool) -> Color {
        // While heating, the ring takes the colour of the target's zone: green, amber or red.
        if heating { return Gauge.zone(link.profileTargetF ?? 495) }
        if link.lightsOff == false, link.lightPattern != .disco {
            let c = link.lightRGB
            return Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
        }
        return .green
    }

    private func caption(heating: Bool) -> String {
        let target = link.profileTargetF.map { "\($0)°" } ?? ""
        return heating ? (target.isEmpty ? "heating" : "to \(target)") : target
    }

    private func temperature(_ f: Int?) -> String { f.map { "\($0)°" } ?? "–" }

    private func clock(_ seconds: Double?) -> String {
        guard let seconds else { return "–:––" }
        let s = Int(seconds.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
