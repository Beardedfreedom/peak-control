import SwiftUI

/// Everything that is not the face: the Peak's readings, the switches, connect and disconnect,
/// and the test log (newest line first).
struct PeakView: View {
    @ObservedObject var link: PeakLink
    @State private var glowWhileIdle = UserDefaults.standard.bool(forKey: "peakGlowWhileIdle")

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(link.headline).font(.headline)
                        Spacer()
                        if !link.verdict.isEmpty {
                            Text(link.verdict)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(link.verdict == "PASS" ? Color.green : Color.orange)
                        }
                    }
                    if !link.deviceName.isEmpty {
                        Text(link.deviceName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 12) {
                    reading("Battery", link.battery.map { "\($0)%" })
                    reading("Chamber", link.chamberF.map { "\($0)°" })
                }
                if let state = link.heatState {
                    Text(PeakProtocol.describe(heatState: state).capitalized)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(state == 7 || state == 8 ? Color.orange : Color.secondary)
                }
            }

            Section {
                Toggle("Glow while idle", isOn: $glowWhileIdle)
                    .onChange(of: glowWhileIdle) { _, on in link.glowWhileIdle = on }
            }

            Section {
                if link.stage == .unlocked {
                    Button("Disconnect") { link.disconnect() }
                } else if link.isBusy {
                    Button("Cancel") { link.disconnect() }
                } else {
                    Button(link.stage == .idle ? "Find Peak" : "Try again") { link.start() }
                }
                if link.stage != .unlocked && !link.isBusy {
                    Button("Forget this Peak", role: .destructive) { link.forget() }
                }
            }

            Section("Log") {
                ForEach(Array(link.log.suffix(80).reversed().enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(line.contains("RESULT") ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationTitle("Peak")
    }

    private func reading(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value ?? "–").font(.title3.weight(.semibold)).monospacedDigit()
        }
    }
}
