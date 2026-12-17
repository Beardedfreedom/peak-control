import SwiftUI

/// Shown for as long as the Peak is heating or in its session, however the session was
/// started (watch, knob, e-reader, phone or the Peak's own button).
struct SessionView: View {
    @ObservedObject var link: PeakLink

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let heating = link.heatState == 7
            let left = link.remaining(at: context.date)
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.14), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: link.sessionProgress(at: context.date))
                        .stroke(ringColor(heating: heating), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.25), value: link.sessionProgress(at: context.date))
                    Image(systemName: heating ? "flame.fill" : "timer")
                        .font(.system(size: 40))
                        .foregroundStyle(ringColor(heating: heating))
                }
                // 124 pt keeps the ring clear of the system clock at the top right.
                .frame(width: 124, height: 124)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(heating ? temperature(link.chamberF) : clock(left))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(caption(heating: heating))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)

                Button("Stop") { link.stopHeat() }
                    .tint(.orange)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func ringColor(heating: Bool) -> Color {
        if heating { return .orange }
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
