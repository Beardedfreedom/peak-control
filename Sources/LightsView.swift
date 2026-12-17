import SwiftUI

/// A full colour wheel: drag on it to pick any hue (round the wheel) and saturation (white in
/// the middle, full colour at the edge), or turn the Digital Crown to go round the hues. The
/// colour shows on the Peak's glow straight away and becomes its session colour.
struct LightsView: View {
    @ObservedObject var link: PeakLink
    /// A favourite hue offered as a one-tap swatch (Peak Control passes its emerald).
    var inkHue: Double? = nil
    @State private var crownHue = 0.0
    @State private var crownReady = false

    // 116 pt keeps the wheel clear of the back button and the title.
    private let wheelSize: CGFloat = 116

    var body: some View {
        VStack(spacing: 6) {
            wheel
                .focusable(true)
                .digitalCrownRotation($crownHue, from: -1000, through: 1000, by: 0.0025,
                                      sensitivity: .medium, isContinuous: true, isHapticFeedbackEnabled: true)
                .onChange(of: crownHue) { _, value in
                    guard crownReady else { return }
                    link.setLightColor(hue: value - floor(value), saturation: max(link.lightSaturation, 0.25))
                }
                .onAppear {
                    crownHue = link.lightHue
                    DispatchQueue.main.async { crownReady = true }
                }

            HStack(spacing: 6) {
                Button {
                    link.turnLightsOff()
                } label: {
                    Label("Off", systemImage: link.lightsOff == true ? "moon.fill" : "moon")
                }
                .tint(link.lightsOff == true ? .indigo : nil)
                .accessibilityAddTraits(link.lightsOff == true ? .isSelected : [])

                Button(link.lightPattern.name) {
                    let all = PeakProtocol.LightPattern.allCases
                    let next = all[((all.firstIndex(of: link.lightPattern) ?? 0) + 1) % all.count]
                    link.choosePattern(next)
                }
                .accessibilityLabel("Pattern: \(link.lightPattern.name). Tap for the next pattern.")

                if let inkHue {
                    Button {
                        crownReady = false
                        crownHue = inkHue
                        link.setLightColor(hue: inkHue, saturation: 1)
                        DispatchQueue.main.async { crownReady = true }
                    } label: {
                        Circle()
                            .fill(Color(hue: inkHue, saturation: 1, brightness: 1))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 1.5))
                    }
                    .accessibilityLabel("Emerald")
                }
            }
            .controlSize(.small)

            Text(link.lightsStatus.isEmpty ? "Drag or turn the crown" : link.lightsStatus)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, 6)
        .navigationTitle("Lights")
    }

    private var wheel: some View {
        let off = link.lightsOff == true
        let c = link.lightRGB
        let chosen = Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
        let radius = wheelSize / 2
        // Hue runs clockwise from 3 o'clock, the way SwiftUI's angles do (y points down).
        let angle = link.lightHue * 2 * .pi
        let markerX = radius + cos(angle) * link.lightSaturation * radius
        let markerY = radius + sin(angle) * link.lightSaturation * radius

        return ZStack {
            Circle()
                .fill(AngularGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 12).map {
                    Color(hue: $0, saturation: 1, brightness: 1)
                }, center: .center, startAngle: .degrees(0), endAngle: .degrees(360)))
            Circle()
                .fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center, startRadius: 0, endRadius: radius))
            if link.lightPattern == .disco && !off {
                Text("Disco")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: Capsule())
            } else if !off {
                Circle()
                    .fill(chosen)
                    .frame(width: 22, height: 22)
                    .overlay(Circle().stroke(.white, lineWidth: 3))
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .position(x: markerX, y: markerY)
            }
        }
        .frame(width: wheelSize, height: wheelSize)
        .opacity(off ? 0.35 : 1)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let dx = value.location.x - radius, dy = value.location.y - radius
                    var hue = atan2(dy, dx) / (2 * .pi)
                    if hue < 0 { hue += 1 }
                    let saturation = min(1, sqrt(dx * dx + dy * dy) / radius)
                    crownReady = false
                    crownHue = hue
                    link.setLightColor(hue: hue, saturation: saturation)
                    DispatchQueue.main.async { crownReady = true }
                }
        )
        .accessibilityElement()
        .accessibilityLabel("Colour wheel")
        .accessibilityValue(off ? "Lights off" : link.lightLabel)
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 1.0 / 24 : -1.0 / 24
            link.setLightColor(hue: link.lightHue + step, saturation: max(link.lightSaturation, 0.25))
        }
    }
}
