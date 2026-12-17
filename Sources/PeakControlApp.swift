import SwiftUI

/// Peak Control: sets a Puffco Peak Pro's temperature, starts and stops a heat and changes its
/// lights, straight from the Apple Watch over Bluetooth. Not made by or affiliated with Puffco.
@main
struct PeakControlApp: App {
    var body: some Scene {
        WindowGroup {
            PeakControlRoot()
        }
    }
}

/// The temperature dial while the Peak is idle; the session (ring, countdown and Stop) while it heats or runs a session, however the heat was started. Lights, heat presets
/// and the Peak's details open from the dial. A remembered Peak is connected to at launch.
struct PeakControlRoot: View {
    @StateObject private var link = PeakLink()
    @State private var showLights = false
    @State private var showPeak = false
    @State private var showHeat = false
    @State private var launched = false

    var body: some View {
        NavigationStack {
            Group {
                if link.inSession {
                    SessionView(link: link)
                } else {
                    PeakDialView(link: link, showLights: $showLights, showPeak: $showPeak, showHeat: $showHeat)
                }
            }
            // The one-tap swatch on the Lights screen is the starting emerald.
            .navigationDestination(isPresented: $showLights) { LightsView(link: link, inkHue: PeakLink.defaultHue) }
            .navigationDestination(isPresented: $showPeak) { PeakView(link: link) }
            .navigationDestination(isPresented: $showHeat) { HeatSettingsView(link: link) }
        }
        .onChange(of: link.inSession) { _, now in
            if now { showLights = false; showPeak = false; showHeat = false }
        }
        .task {
            guard !launched else { return }
            launched = true
            #if DEBUG
            // `demo` set to session, heating, lights or idle fills in made-up readings (simulator checks).
            if let kind = UserDefaults.standard.string(forKey: "demo") {
                link.startDemo(kind)
                return
            }
            #endif
            if link.hasRememberedPeak && link.stage == .idle { link.start() }
        }
    }
}
