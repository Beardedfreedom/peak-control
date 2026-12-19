import Combine
import CoreBluetooth
import Foundation
import WatchKit

/// Finds a Puffco Peak Pro, pairs with it, unlocks it and reads it, straight from the watch.
///
/// The steps and their order follow the PeakDial ESP32 firmware, which was checked against a real Peak Pro:
/// connect → read the version characteristic → subscribe to replies → ask for the access
/// seed → answer with the unlock token → read paths. Everything is written to an on-screen
/// log and to `Documents/peak-link-log.txt` so a run can be read back afterwards.
///
/// All Bluetooth callbacks arrive on the main queue (the central is created with `queue: nil`),
/// and every other entry point is called from SwiftUI on the main thread, so the state below
/// is only ever touched from one thread. That is what `@unchecked Sendable` stands for.
final class PeakLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    enum Stage: Equatable {
        case idle, waitingForBluetooth, scanning, connecting, discovering, unlocking, unlocked, stopped
    }

    @Published private(set) var stage: Stage = .idle
    @Published private(set) var headline = "Ready"
    @Published private(set) var hint = "Wake the Peak, then tap Find Peak."
    @Published private(set) var verdict = ""
    @Published private(set) var log: [String] = []
    @Published private(set) var battery: Int?
    @Published private(set) var chamberF: Int?
    @Published private(set) var heatState: Int?
    @Published private(set) var deviceName = ""
    @Published private(set) var firmware = ""
    /// The Peak's own "stealth" setting as last read or written: true = its lights stay off.
    @Published private(set) var lightsOff: Bool?

    // The light colour, picked on a colour wheel (hue 0…1 round the wheel, saturation 0…1 from the
    // white centre out) and remembered on the watch. Brightness stays full: the Peak's LEDs are dim enough.
    @Published private(set) var lightHue: Double = UserDefaults.standard.object(forKey: "peakLightHue") as? Double ?? PeakLink.defaultHue
    @Published private(set) var lightSaturation: Double = UserDefaults.standard.object(forKey: "peakLightSaturation") as? Double ?? 0.8
    @Published private(set) var lightPattern: PeakProtocol.LightPattern =
        PeakProtocol.LightPattern(rawValue: UInt8(clamping: UserDefaults.standard.integer(forKey: "peakLightPattern"))) ?? .solid
    @Published private(set) var lightsStatus = ""

    // The session timer, as the Peak reports it, plus the saved profile as a fallback.
    @Published private(set) var sessionElapsed: Double?
    @Published private(set) var sessionTotal: Double?
    @Published private(set) var profileTargetF: Int?
    @Published private(set) var profileSeconds: Int?

    /// Keep the Peak glowing in the chosen colour while idle (2 hours), instead of a short preview.
    var glowWhileIdle: Bool {
        get { UserDefaults.standard.bool(forKey: "peakGlowWhileIdle") }
        set { UserDefaults.standard.set(newValue, forKey: "peakGlowWhileIdle"); scheduleLightSend() }
    }

    /// The chosen colour as 0…255 RGB (HSV with full brightness).
    var lightRGB: (r: UInt8, g: UInt8, b: UInt8) { Self.rgb(hue: lightHue, saturation: lightSaturation) }

    static func rgb(hue: Double, saturation: Double) -> (r: UInt8, g: UInt8, b: UInt8) {
        let h = (hue - floor(hue)) * 6, s = min(1, max(0, saturation))
        let i = Int(h) % 6, f = h - floor(h)
        let p = 1 - s, q = 1 - s * f, t = 1 - s * (1 - f)
        let (r, g, b): (Double, Double, Double)
        switch i {
        case 0: (r, g, b) = (1, t, p)
        case 1: (r, g, b) = (q, 1, p)
        case 2: (r, g, b) = (p, 1, t)
        case 3: (r, g, b) = (p, q, 1)
        case 4: (r, g, b) = (t, p, 1)
        default: (r, g, b) = (1, p, q)
        }
        return (UInt8((r * 255).rounded()), UInt8((g * 255).rounded()), UInt8((b * 255).rounded()))
    }

    /// The starting light colour: an emerald green.
    static let defaultHue = 0.3944

    /// True while the Peak is heating (7) or in its session (8).
    var inSession: Bool { stage == .unlocked && (heatState == 7 || heatState == 8) }

    // MARK: Bluetooth objects

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var command: CBCharacteristic?
    private var reply: CBCharacteristic?
    private var wantsScan = false
    private var othersSeen: [String] = []

    // MARK: One command in flight at a time

    private enum Op {
        case seed
        case unlock(legacy: Bool)
        case read(String)
        case write(path: String, data: Data, note: String, offset: UInt16 = 0, flags: UInt8 = 0)
    }

    private var queue: [Op] = []
    private var inflight: (seq: UInt16, op: Op)?
    private var seq: UInt16 = 0
    private var lastHandledSeq: UInt16 = 0
    private var seed = Data()
    private var seedTries = 0
    private let maxSeedTries = 30   // about a minute at 2 s each
    private var generation = 0      // bumped on every new attempt so old timers do nothing
    private var commandToken = 0    // bumped on every send so an old timeout does nothing
    private var pollTimer: Timer?
    private var pollTick = 0
    private var gotBattery = false

    // One tap of Find Peak is one run: the watch asks for a connection once and leaves the
    // request open for the whole run, while it keeps listening to what the Peak advertises.
    private let runLength: TimeInterval = 150
    private var runEnds = Date()
    private var requests = 0
    private var connectStarted = Date()
    private var connectedAt: Date?
    private var dropsAfterConnect = 0
    private var advertCount = 0
    private var lastAdvert: Date?
    private var lastRSSI = 0
    private var lastSignature = ""
    private var advertChanges = 0
    private var ticker: Timer?
    private var ticks = 0
    private var keepAwake: KeepAwake?
    private var observers: [NSObjectProtocol] = []
    private var needsPairing = false     // the Peak has refused an unencrypted link in this run
    private var pairingRefusals = 0

    private let started = Date()
    private let logURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("peak-link-log.txt")

    private let knownPeakKey = "knownPeakIdentifier"

    // Lights off (stealth) or on, as last chosen on this watch.
    private let lightsOffKey = "wantPeakLightsOff"
    // Nothing is forced: the Peak keeps its lights as they are until a choice is made here.
    private var wantsLightsOff: Bool? { UserDefaults.standard.object(forKey: lightsOffKey) as? Bool }
    private var lightPreferenceApplied = false
    private var pendingLightLabel: String?
    private var lightSendToken = 0
    private let previewSeconds: Double = 8
    private var elapsedAt = Date()
    private var activeSince: Date?
    #if DEBUG
    private var isDemo = false
    #endif

    override init() {
        super.init()
        let app = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "the app"
        add("Peak link in \(app) · \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // A gap in the log is ambiguous by itself; these two lines say when the app was put aside.
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: WKApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.add("App went inactive (screen dimmed or wrist down)")
        })
        observers.append(center.addObserver(forName: WKApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.add("App active")
            // The keep-running session can only start while the app is in front, and it lasts
            // about ten minutes; each time the wrist comes up, start a fresh one if it has ended.
            if self.isBusy || self.stage == .unlocked { self.stayRunning(true) }
        })
    }

    // MARK: - Buttons

    /// Starts a fresh attempt: drop any link, then go straight to a remembered Peak or scan.
    func start() {
        generation += 1
        dropLink(log: false)
        verdict = ""
        wantsScan = true
        requests = 0
        dropsAfterConnect = 0
        advertCount = 0
        lastAdvert = nil
        lastSignature = ""
        advertChanges = 0
        needsPairing = false
        pairingRefusals = 0
        runEnds = Date().addingTimeInterval(runLength)
        stayRunning(true)
        if central == nil {
            // Created on first use so the Bluetooth permission prompt appears after a tap.
            set(.waitingForBluetooth, "Starting Bluetooth", "If the watch asks, allow Bluetooth.")
            central = CBCentralManager(delegate: self, queue: nil)
        } else {
            beginIfPoweredOn()
        }
    }

    func disconnect() {
        generation += 1
        dropLink(log: true)
        stayRunning(false)
        set(.idle, "Disconnected", "Tap Find Peak to try again.")
    }

    var hasRememberedPeak: Bool { UserDefaults.standard.string(forKey: knownPeakKey) != nil }

    private static let infinity = Data([0x00, 0x00, 0x80, 0x7f])

    /// Forgets the remembered Peak so the next attempt scans from scratch.
    func forget() {
        UserDefaults.standard.removeObject(forKey: knownPeakKey)
        add("Forgot the remembered Peak")
    }

    /// Writes the heat profile (target and length) without starting it.
    func setProfile(tempF: Int, seconds: Int) {
        guard stage == .unlocked else { return }
        let t = min(620, max(400, tempF)), s = min(180, max(15, seconds))
        enqueueProfile(tempF: t, seconds: s)
        pump()
    }

    /// Writes the profile, then sends the start command. The Peak's heater turns on.
    func heat(tempF: Int, seconds: Int) {
        guard stage == .unlocked else { return }
        let t = min(620, max(400, tempF)), s = min(180, max(15, seconds))
        enqueueProfile(tempF: t, seconds: s)
        queue.append(.write(path: PeakProtocol.Path.modeCommand, data: Data([PeakProtocol.startHeat]), note: "start heat"))
        pump()
    }

    /// Turns the Peak's lights off (stealth) or back on, and remembers the choice. Stealth is a
    /// setting saved on the Peak itself, so it also applies when the knob, e-reader or phone drive it.
    func setLightsOff(_ off: Bool) {
        UserDefaults.standard.set(off, forKey: lightsOffKey)
        guard stage == .unlocked else { return }
        enqueueLights(off: off)
        pump()
    }

    /// A new colour from the wheel or the crown. Sent once the wheel has been still for a moment.
    func setLightColor(hue: Double, saturation: Double) {
        lightHue = hue - floor(hue)
        lightSaturation = min(1, max(0, saturation))
        UserDefaults.standard.set(lightHue, forKey: "peakLightHue")
        UserDefaults.standard.set(lightSaturation, forKey: "peakLightSaturation")
        scheduleLightSend()
    }

    func choosePattern(_ pattern: PeakProtocol.LightPattern) {
        lightPattern = pattern
        UserDefaults.standard.set(Int(pattern.rawValue), forKey: "peakLightPattern")
        scheduleLightSend()
    }

    func turnLightsOff() {
        lightSendToken += 1
        lightsStatus = "Turning lights off…"
        setLightsOff(true)
    }

    var lightLabel: String {
        let c = lightRGB
        let hex = String(format: "#%02X%02X%02X", c.r, c.g, c.b)
        return lightPattern == .disco ? "Disco" : "\(hex) · \(lightPattern.name)"
    }

    /// Turning the crown or dragging produces many colours a second; only the last one is sent.
    private func scheduleLightSend() {
        lightSendToken += 1
        let token = lightSendToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.lightSendToken == token else { return }
            self.sendLights()
        }
    }

    /// The colour goes to two places on the Peak:
    /// - the glow (lantern), which shows straight away on an idle Peak. It stays on for a short
    ///   preview, or for 2 hours with Glow while idle. The first on-watch colour test wrote only
    ///   the session colour, every write was accepted, and nothing visible changed on the idle Peak.
    /// - the session colour (heat profile 0), which shows while heating and during the session.
    private func sendLights() {
        UserDefaults.standard.set(false, forKey: lightsOffKey)
        let label = lightLabel
        #if DEBUG
        if isDemo { lightsStatus = "Demo: nothing sent"; lightsOff = false; return }
        #endif
        guard stage == .unlocked else { lightsStatus = "Connect first"; return }
        let c = lightRGB
        let document = PeakProtocol.colorDocument(lightPattern, r: c.r, g: c.g, b: c.b)
        let pieces = PeakProtocol.colorPieces(document)
        let glow = glowWhileIdle
        // A newer choice replaces any colour still waiting to go.
        queue.removeAll { if case .write(let path, _, _, _, _) = $0 { return Self.isLightPath(path) } else { return false } }
        queue.append(.write(path: PeakProtocol.Path.stealth, data: Data([0]), note: "Peak lights on"))
        for (n, piece) in pieces.enumerated() {
            queue.append(.write(path: PeakProtocol.Path.lanternColor, data: piece.data,
                                note: "glow \(label) (\(n + 1)/\(pieces.count))", offset: piece.offset, flags: piece.flags))
        }
        queue.append(.write(path: PeakProtocol.Path.lanternTime, data: PeakProtocol.bytes(Float(glow ? 7200 : previewSeconds + 2)),
                            note: glow ? "glow for 2 hours" : "glow for a short preview"))
        queue.append(.write(path: PeakProtocol.Path.lanternCommand, data: Data([1]), note: "glow on"))
        for (n, piece) in pieces.enumerated() {
            queue.append(.write(path: PeakProtocol.Path.sessionColor, data: piece.data,
                                note: "session colour \(label) (\(n + 1)/\(pieces.count))", offset: piece.offset, flags: piece.flags))
        }
        pendingLightLabel = label
        lightsStatus = "Sending…"
        pump()
        if !glow {
            // End the preview ourselves too, in case the Peak keeps the glow on past its timer.
            let token = lightSendToken
            DispatchQueue.main.asyncAfter(deadline: .now() + previewSeconds) { [weak self] in
                guard let self, self.lightSendToken == token, !self.glowWhileIdle, self.stage == .unlocked else { return }
                self.queue.append(.write(path: PeakProtocol.Path.lanternCommand, data: Data([0]), note: "preview over: glow off"))
                self.pump()
            }
        }
    }

    private static func isLightPath(_ path: String) -> Bool {
        [PeakProtocol.Path.sessionColor, PeakProtocol.Path.stealth, PeakProtocol.Path.lanternCommand,
         PeakProtocol.Path.lanternColor, PeakProtocol.Path.lanternTime].contains(path)
    }

    /// Seconds left in the session, from the Peak's own timer when it has reported one.
    func remaining(at date: Date) -> Double? {
        guard heatState == 8 else { return nil }
        if let total = sessionTotal, total > 1, let elapsed = sessionElapsed {
            return max(0, total - (elapsed + date.timeIntervalSince(elapsedAt)))
        }
        if let since = activeSince, let seconds = profileSeconds {
            return max(0, Double(seconds) - date.timeIntervalSince(since))
        }
        return nil
    }

    /// 0…1 for the ring: chamber temperature while heating, time left during the session.
    func sessionProgress(at date: Date) -> Double {
        if heatState == 7, let chamber = chamberF, let target = profileTargetF, target > 80 {
            return min(1, max(0, Double(chamber - 80) / Double(target - 80)))
        }
        if let left = remaining(at: date) {
            let total = (sessionTotal ?? 0) > 1 ? sessionTotal! : Double(profileSeconds ?? 0)
            return total > 0 ? min(1, max(0, left / total)) : 0
        }
        return 0
    }

    #if DEBUG
    /// Fills in made-up readings so the screens can be checked in the simulator (`-demo session`).
    func startDemo(_ kind: String) {
        isDemo = true
        set(.unlocked, "Unlocked (demo)", "Demo data: no Peak is connected.")
        verdict = "PASS"
        battery = 69
        firmware = "33"
        // `demoTarget` picks the demo's target temperature (screenshots of each colour zone).
        profileTargetF = UserDefaults.standard.object(forKey: "demoTarget") as? Int ?? 495
        profileSeconds = 50
        lightsOff = false
        switch kind {
        case "session":
            heatState = 8; chamberF = 495; sessionTotal = 50; sessionElapsed = 8; elapsedAt = Date()
            activeSince = Date().addingTimeInterval(-8)
        case "heating":
            heatState = 7; chamberF = 388
        default:
            heatState = 5; chamberF = 76
        }
        add("Demo mode (\(kind)): no Bluetooth")
    }
    #endif

    /// The Peak has reached temperature: three strong taps about half a second apart, so it's
    /// felt even with the wrist down (the keep-running session keeps the app awake while it heats).
    private func readyAlert() {
        add("Ready: three taps on the wrist")
        for (n, delay) in [0.0, 0.55, 1.1].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                WKInterfaceDevice.current().play(n == 2 ? .success : .notification)
            }
        }
    }

    private func enqueueLights(off: Bool) {
        queue.append(.write(path: PeakProtocol.Path.stealth, data: Data([off ? 1 : 0]), note: off ? "Peak lights off" : "Peak lights on"))
        // The PeakDial firmware also switches the ambient glow (lantern) off when it goes dark.
        if off { queue.append(.write(path: PeakProtocol.Path.lanternCommand, data: Data([0]), note: "lantern off")) }
    }

    func stopHeat() {
        guard stage == .unlocked else { return }
        // Stop jumps the queue: anything waiting (including a pending start) is dropped first.
        queue.removeAll()
        queue.append(.write(path: PeakProtocol.Path.modeCommand, data: Data([PeakProtocol.stopHeat]), note: "stop heat"))
        pump()
    }

    private func enqueueProfile(tempF: Int, seconds: Int) {
        profileTargetF = tempF
        profileSeconds = seconds
        let celsius = PeakProtocol.celsius(fromFahrenheit: tempF)
        queue.append(.write(path: PeakProtocol.Path.profileTemp, data: PeakProtocol.bytes(celsius), note: "set \(tempF)°F"))
        queue.append(.write(path: PeakProtocol.Path.profileTime, data: PeakProtocol.bytes(Float(seconds)), note: "set \(seconds) s"))
        queue.append(.write(path: PeakProtocol.Path.profileSlot, data: Data([0]), note: "select profile 0"))
    }

    // MARK: - Finding and connecting

    private func beginIfPoweredOn() {
        guard wantsScan, let central else { return }
        switch central.state {
        case .poweredOn:
            wantsScan = false
            beginRun()
        case .unauthorized:
            fail("Bluetooth is not allowed for this app", hint: "On the watch: Settings → Privacy & Security → Bluetooth → Peak Control.")
        case .poweredOff:
            fail("Bluetooth is off", hint: "Turn Bluetooth on in the watch's Settings.")
        case .unsupported:
            fail("No Bluetooth here", hint: "This is expected in the simulator. Run it on the watch.")
        default:
            set(.waitingForBluetooth, "Starting Bluetooth", "")
        }
    }

    private func rememberedPeak() -> CBPeripheral? {
        guard let text = UserDefaults.standard.string(forKey: knownPeakKey), let id = UUID(uuidString: text) else { return nil }
        return central?.retrievePeripherals(withIdentifiers: [id]).first
    }

    private func beginRun() {
        othersSeen = []
        add("Run started: \(Int(runLength)) s to get a connection")
        set(.scanning, "Looking for the Peak", "Wake the Peak, then hold its button about 7 s until it flashes blue.")
        if let known = rememberedPeak() {
            add("Remembered Peak: asking for a connection straight away")
            requestConnection(known)
        }
        listen()
        ticks = 0
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Listens to every advertisement, repeats included, so the log shows whether the Peak
    /// keeps advertising, how strong it is, and when what it advertises changes.
    private func listen() {
        central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    /// Core Bluetooth keeps a connection request open until it succeeds, so one request covers
    /// the whole run: the moment the Peak starts accepting (pairing mode), the link comes up.
    private func requestConnection(_ target: CBPeripheral) {
        guard let central else { return }
        peripheral = target
        target.delegate = self
        requests += 1
        connectStarted = Date()
        connectedAt = nil
        stage = .connecting
        add("Connection requested (#\(requests)); the watch keeps asking until the Peak accepts")
        central.connect(target, options: nil)
    }

    private func tick() {
        let waitingToPair = stage == .unlocking && needsPairing
        guard stage == .scanning || stage == .connecting || waitingToPair else { return }
        ticks += 1
        let left = max(0, Int(runEnds.timeIntervalSinceNow.rounded()))
        let what = waitingToPair ? "Waiting for blue" : stage == .connecting ? "Asking the Peak" : "Looking for the Peak"
        headline = what + String(format: " · %d:%02d", left / 60, left % 60)
        if stage == .connecting {
            hint = "Keep the watch close to the Peak."
        }
        if ticks % 10 == 0 {
            if waitingToPair {
                add("Still waiting for pairing mode: refused \(pairingRefusals) times so far")
            } else {
                let seen = lastAdvert.map { String(format: "last %.1f s ago at %d dBm", Date().timeIntervalSince($0), lastRSSI) } ?? "none yet"
                let waiting = stage == .connecting ? String(format: ", request open %.0f s", Date().timeIntervalSince(connectStarted)) : ""
                add("Still trying: \(advertCount) adverts from the Peak (\(seen))\(waiting)")
            }
        }
        guard left == 0 else { return }
        if waitingToPair {
            fail("Pairing did not go through", hint: "The Peak refused an encrypted link \(pairingRefusals) times. If it was flashing blue during this run, the watch probably cannot pair with it.")
        } else {
            endRunWithoutLink()
        }
    }

    private func endRunWithoutLink() {
        let adverts = advertCount, drops = dropsAfterConnect
        add("Summary: \(adverts) adverts heard, \(requests) connection requests, \(drops) connected then lost")
        if adverts == 0 {
            let others = othersSeen.isEmpty ? "no named devices" : othersSeen.prefix(8).joined(separator: ", ")
            add("Nothing that looks like a Peak. Seen: \(others)")
            fail("No Peak found", hint: "A Peak that is asleep, or already connected to something else, does not show up. Wake it and try again.")
        } else if drops > 0 {
            fail("Peak did not hold the link", hint: "It connected \(drops) time(s) and was lost within moments each time.")
        } else {
            fail("Peak never accepted the watch", hint: "It advertised but ignored the watch for the whole run. If it was flashing blue during this run, the watch probably cannot connect to it directly.")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        add("Bluetooth state: \(Self.name(central.state))")
        beginIfPoweredOn()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard stage == .scanning || stage == .connecting else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map { $0.uuidString.uppercased() }
        let lowered = name.lowercased()
        let byName = lowered.contains("peak") || lowered.contains("puffco")
        let byService = services.contains(PeakProtocol.loraxService) || services.contains { PeakProtocol.classicServices.contains($0) }
        guard byName || byService || peripheral === self.peripheral else {
            if !name.isEmpty, !othersSeen.contains(name) { othersSeen.append(name) }
            return
        }
        advertCount += 1
        lastAdvert = Date()
        lastRSSI = RSSI.intValue
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber).map { $0.boolValue ? "connectable" : "NOT connectable" } ?? "connectable: not stated"
        let maker = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data).map { PeakProtocol.hex($0) } ?? "none"
        let serviceData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:])
            .map { "\($0.key.uuidString.prefix(8))=\(PeakProtocol.hex($0.value))" }.sorted().joined(separator: " ")
        let signature = [name, connectable, maker, serviceData, services.map { String($0.prefix(8)) }.sorted().joined(separator: ",")].joined(separator: "|")
        if signature != lastSignature {
            advertChanges += 1
            if advertChanges <= 12 {
                let lead = lastSignature.isEmpty ? "Found" : "Advert changed:"
                add("\(lead) '\(name)' at \(RSSI) dBm, \(connectable), maker data \(maker)\(serviceData.isEmpty ? "" : ", service data " + serviceData)")
            } else if advertChanges == 13 {
                add("The advert keeps changing; not logging further changes")
            }
            lastSignature = signature
        }
        if self.peripheral == nil { requestConnection(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        central.stopScan()
        connectedAt = Date()
        add(String(format: "Connected after %.1f s. Reading services", Date().timeIntervalSince(connectStarted)))
        set(.discovering, "Connected", "Reading what the Peak offers.")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        add("Connection request failed: \(Self.describe(error))")
        if let hint = Self.pairingHint(for: error) { return fail("Could not connect", hint: hint) }
        relink()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        let lived = connectedAt.map { Date().timeIntervalSince($0) } ?? 0
        add(String(format: "Disconnected after %.1f s: ", lived) + Self.describe(error))
        switch stage {
        case .idle, .stopped:
            dropLink(log: false)
        case .unlocked:
            fail("Link dropped", hint: "Tap Try again to reconnect.")
        default:
            // A pairing refusal is a real answer, so stop there. Anything else is a lost link: ask again.
            if let hint = Self.pairingHint(for: error) { return fail("Pairing did not go through", hint: hint) }
            dropsAfterConnect += 1
            relink()
        }
    }

    /// The link was lost before pairing: ask the same Peak again and go back to listening.
    private func relink() {
        guard let target = peripheral, Date() < runEnds, dropsAfterConnect < 12 else { return endRunWithoutLink() }
        command = nil
        reply = nil
        queue = []
        inflight = nil
        commandToken += 1
        seq = 0
        requestConnection(target)
        listen()
    }

    // MARK: - Services and characteristics

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            add("Service discovery failed: \(Self.describe(error))")
            return fail("Could not read services", hint: Self.pairingHint(for: error) ?? "Try again.")
        }
        let services = peripheral.services ?? []
        add("Services: \(services.map { String($0.uuid.uuidString.prefix(8)) }.joined(separator: " "))")
        if let lorax = services.first(where: { $0.uuid.uuidString.uppercased() == PeakProtocol.loraxService }) {
            peripheral.discoverCharacteristics(nil, for: lorax)
        } else if services.contains(where: { PeakProtocol.classicServices.contains($0.uuid.uuidString.uppercased()) }) {
            fail("Older Peak firmware", hint: "This Peak speaks the older protocol. The test only covers the current one.")
        } else {
            fail("Not a Peak Pro", hint: "No Puffco service on this device.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            add("Characteristic discovery failed: \(Self.describe(error))")
            return fail("Could not read the Peak service", hint: Self.pairingHint(for: error) ?? "Try again.")
        }
        var version: CBCharacteristic?
        for item in service.characteristics ?? [] {
            let id = item.uuid.uuidString.uppercased()
            add("  \(id.prefix(8)) \(Self.name(item.properties))")
            if id.hasPrefix(PeakProtocol.versionPrefix) { version = item }
            if id.hasPrefix(PeakProtocol.commandPrefix) { command = item }
            if id.hasPrefix(PeakProtocol.replyPrefix) { reply = item }
        }
        guard command != nil, let reply else {
            return fail("Peak service is missing parts", hint: "The command or reply channel was not found.")
        }
        add("Write limit: \(peripheral.maximumWriteValueLength(for: .withoutResponse)) bytes")
        set(.unlocking, "Pairing and unlocking", "If the watch asks to pair, tap Pair.")
        // Reading the version first is what the ESP32 build does to prime the Peak.
        if let version { peripheral.readValue(for: version) }
        peripheral.setNotifyValue(true, for: reply)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic === reply else { return }
        if let error {
            if Self.wantsPairing(error) { return waitForPairing(thenRetry: .subscribe, error: error) }
            add("Could not subscribe to replies: \(Self.describe(error))")
            return fail("Could not open the reply channel", hint: "Try again.")
        }
        add("Subscribed to replies")
        // Short settle time before the first command, as on the ESP32 (150 ms).
        askForSeed(after: 0.2)
    }

    private func askForSeed(after delay: TimeInterval) {
        let run = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == run, self.stage == .unlocking, self.peripheral?.state == .connected else { return }
            self.seedTries = 0
            self.inflight = nil
            self.queue = [.seed]
            self.pump()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic === reply {
            if let error { return add("Reply channel error: \(Self.describe(error))") }
            if let value = characteristic.value { handleReply(value) }
            return
        }
        // Anything else is the version read.
        if let error {
            add("Version read failed: \(Self.describe(error))")
            if let hint = Self.pairingHint(for: error) { self.hint = hint }
        } else {
            add("Lorax version: \(PeakProtocol.hex(characteristic.value ?? Data()))")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let error else { return }
        if stage == .unlocking, Self.wantsPairing(error) { return waitForPairing(thenRetry: .seed, error: error) }
        add("Write refused: \(Self.describe(error))")
        if stage == .unlocking { fail("Peak refused the command", hint: "Try again.") }
    }

    private enum PairingRetry { case seed, subscribe }

    /// The Peak answered "this link is not encrypted". That is what it says to a controller it
    /// has not paired with yet (the third on-watch run stopped here 0.1 s after connecting,
    /// before there was time to press anything). So stay connected and keep asking while the
    /// Peak is put into pairing mode; the first request it accepts carries on to the unlock.
    private func waitForPairing(thenRetry retry: PairingRetry, error: Error) {
        inflight = nil
        commandToken += 1
        queue = []
        pairingRefusals += 1
        if !needsPairing {
            needsPairing = true
            runEnds = max(runEnds, Date().addingTimeInterval(120))
            add("The Peak wants an encrypted link (\(Self.describe(error))). Staying connected and asking again every 2.5 s")
        }
        hint = "Now hold the Peak's button about 7 s until it flashes blue. If the watch asks to pair, tap Pair."
        switch retry {
        case .seed:
            askForSeed(after: 2.5)
        case .subscribe:
            let run = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, self.generation == run, self.stage == .unlocking,
                      let link = self.peripheral, link.state == .connected, let reply = self.reply else { return }
                link.setNotifyValue(true, for: reply)
            }
        }
    }

    // MARK: - Commands

    private func pump() {
        #if DEBUG
        if isDemo { queue.removeAll(); return }
        #endif
        guard inflight == nil, !queue.isEmpty, let command, let peripheral, peripheral.state == .connected else { return }
        let op = queue.removeFirst()
        seq = seq == 0xffff ? 1 : seq + 1
        let packet: Data
        switch op {
        case .seed:
            seedTries += 1
            if !needsPairing, seedTries <= 3 { add("→ ask for access seed (try \(seedTries))") }
            packet = PeakProtocol.packet(seq: seq, opcode: .getAccessSeed)
        case .unlock(let legacy):
            add("→ unlock\(legacy ? " with the older key" : "")")
            packet = PeakProtocol.packet(seq: seq, opcode: .unlockAccess, payload: PeakProtocol.unlockToken(seed: seed, legacy: legacy))
        case .read(let path):
            packet = PeakProtocol.packet(seq: seq, opcode: .readShort, payload: PeakProtocol.readPayload(path: path))
        case .write(let path, let data, let note, let offset, let flags):
            add("→ \(note)")
            packet = PeakProtocol.packet(seq: seq, opcode: .writeShort, payload: PeakProtocol.writePayload(path: path, data: data, offset: offset, flags: flags))
        }
        // A write that expects an answer is the one that makes the watch start pairing and
        // that reports a refusal, so prefer it whenever the Peak allows it.
        let type: CBCharacteristicWriteType = command.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(packet, for: command, type: type)
        inflight = (seq, op)
        commandToken += 1
        let token = commandToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.commandToken == token, self.inflight != nil else { return }
            self.timedOut()
        }
    }

    private func timedOut() {
        guard let stuck = inflight else { return }
        inflight = nil
        switch stuck.op {
        case .seed:
            // The watch's "Pair?" prompt can sit on screen for a while, and the Peak answers
            // nothing until it is accepted: the first pairing took 7 s and four tries were not enough.
            if seedTries < maxSeedTries {
                if seedTries <= 3 || seedTries % 5 == 0 { add("No seed yet (try \(seedTries)): asking again") }
                queue.insert(.seed, at: 0)
            } else {
                return fail("Peak did not answer", hint: "Connected, but the Peak stayed silent. That usually means the link is not paired: hold its button about 7 s until it flashes blue, then try again.")
            }
        case .unlock:
            return fail("No answer to the unlock", hint: "Try again with the Peak in pairing mode (blue).")
        case .read(let path):
            add("No answer reading \(path)")
        case .write(let path, _, let note, _, _):
            add("✗ \(note): no answer")
            if Self.isLightPath(path) { lightsStatus = "No answer. Try again."; pendingLightLabel = nil }
            dropQueuedWrites()
        }
        pump()
    }

    private func handleReply(_ data: Data) {
        guard let answer = PeakProtocol.parseReply(data) else { return }
        guard let current = inflight, current.seq == answer.seq else {
            // The Peak repeats some notifications; only mention replies that are new.
            if answer.seq != lastHandledSeq { add("Unexpected reply seq \(answer.seq) status \(answer.status)") }
            return
        }
        inflight = nil
        lastHandledSeq = answer.seq
        switch current.op {
        case .seed:
            if answer.status == 0, answer.payload.count >= 16 {
                seed = Data(Array(answer.payload).prefix(16))
                add(needsPairing ? "← access seed received after \(pairingRefusals) refusals: the link is encrypted now" : "← access seed received")
                needsPairing = false
                queue.insert(.unlock(legacy: false), at: 0)
            } else if seedTries < maxSeedTries {
                add("← seed request answered with status \(answer.status), \(answer.payload.count) bytes")
                queue.insert(.seed, at: 0)
            } else {
                return fail("Peak would not give a seed", hint: "Status \(answer.status). Try again with the Peak in pairing mode (blue).")
            }
        case .unlock(let legacy):
            if answer.status == 0 {
                unlocked()
            } else if !legacy {
                add("← unlock refused (status \(answer.status)): trying the older key")
                queue.insert(.unlock(legacy: true), at: 0)
            } else {
                return fail("Peak refused the unlock", hint: "Both keys were refused (status \(answer.status)). The firmware may have changed.")
            }
        case .read(let path):
            if answer.status == 0 { apply(path: path, payload: answer.payload) } else { add("← \(path) status \(answer.status)") }
        case .write(let path, let data, let note, _, _):
            if answer.status == 0 {
                add("← ✓ \(note)")
                if path == PeakProtocol.Path.stealth {
                    let off = Array(data).first == 1
                    lightsOff = off
                    if off { lightsStatus = "Lights off · saved" }
                    else if pendingLightLabel == nil { lightsStatus = "Lights on · saved" }
                }
                // The last piece of a colour set: both the glow and the session colour are stored.
                if path == PeakProtocol.Path.sessionColor, pendingLightLabel != nil,
                   !queue.contains(where: { if case .write(let p, _, _, _, _) = $0 { return p == PeakProtocol.Path.sessionColor } else { return false } }) {
                    lightsStatus = "Saved on the Peak"
                    pendingLightLabel = nil
                }
            } else {
                add("← ✗ \(note) refused (status \(answer.status))")
                if Self.isLightPath(path) { lightsStatus = "Refused (status \(answer.status))"; pendingLightLabel = nil }
                dropQueuedWrites()
            }
        }
        pump()
    }

    /// A refused or unanswered write cancels the writes behind it, so a heat start never
    /// follows a profile the Peak did not accept.
    private func dropQueuedWrites() {
        queue.removeAll { if case .write = $0 { return true } else { return false } }
    }

    private func unlocked() {
        add("← UNLOCKED. The watch is talking to the Peak.")
        if let id = peripheral?.identifier { UserDefaults.standard.set(id.uuidString, forKey: knownPeakKey) }
        set(.unlocked, "Unlocked", "Reading the Peak.")
        gotBattery = false
        lightPreferenceApplied = false
        let p = PeakProtocol.Path.self
        queue.append(contentsOf: [p.name, p.firmware, p.battery, p.charging, p.heatState, p.chamberTemp, p.profileTemp, p.profileTime, p.stealth].map { Op.read($0) })
        pollTick = 0
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        guard stage == .unlocked, inflight == nil, queue.isEmpty else { return }
        pollTick += 1
        queue.append(.read(PeakProtocol.Path.heatState))
        queue.append(.read(PeakProtocol.Path.chamberTemp))
        if heatState == 7 || heatState == 8 {
            queue.append(.read(PeakProtocol.Path.elapsed))
            queue.append(.read(PeakProtocol.Path.total))
        }
        if pollTick % 20 == 0 { queue.append(.read(PeakProtocol.Path.battery)) }
        pump()
    }

    private func apply(path: String, payload: Data) {
        let p = PeakProtocol.Path.self
        switch path {
        case p.name:
            deviceName = PeakProtocol.text(payload)
            add(deviceName.isEmpty ? "← name: empty reply (\(payload.count) bytes)" : "← name: \(deviceName)")
        case p.firmware:
            // Text when it is text, otherwise a small number (this Peak answers the byte 0x21 = 33).
            let text = PeakProtocol.text(payload)
            let readable = text.count >= 2 && text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7f }
            firmware = readable ? text : PeakProtocol.number(payload).map(String.init) ?? PeakProtocol.hex(payload)
            add("← firmware: \(firmware)")
        case p.battery:
            guard let value = PeakProtocol.float(payload), (0...100).contains(value) else { return add("← battery: odd reply \(PeakProtocol.hex(payload))") }
            let percent = Int(value.rounded())
            if battery != percent { add("← battery: \(percent)%") }
            battery = percent
            if !gotBattery {
                gotBattery = true
                verdict = "PASS"
                hint = "Paired, unlocked and read. Try Set, Heat and Stop below."
                add("RESULT: PASS. Paired, unlocked and read the battery from the watch.")
            }
        case p.chamberTemp:
            guard let value = PeakProtocol.float(payload), (0...450).contains(value) else { return add("← chamber: odd reply \(PeakProtocol.hex(payload))") }
            let f = PeakProtocol.fahrenheit(fromCelsius: value)
            if chamberF == nil { add("← chamber: \(f)°F") }
            chamberF = f
        case p.heatState:
            guard let byte = Array(payload).first, payload.count == 1 else { return add("← state: odd reply \(PeakProtocol.hex(payload))") }
            let state = Int(byte)
            if heatState != state {
                add("← state: \(byte) (\(PeakProtocol.describe(heatState: state)))")
                // A new phase: the next timer readings are logged once, to see what they count.
                sessionElapsed = nil
                if state == 8 { activeSince = Date() }
                // Heating just finished: the Peak is at temperature and ready to use.
                if state == 8, heatState == 7 { readyAlert() }
                if state != 7 && state != 8 { sessionTotal = nil; activeSince = nil }
            }
            heatState = state
        case p.elapsed:
            // Between sessions the Peak reports +infinity (0000807f): no timer running.
            if payload == Self.infinity { sessionElapsed = nil; return }
            guard let value = PeakProtocol.float(payload), (0...600).contains(value) else { return add("← timer: odd reply \(PeakProtocol.hex(payload))") }
            if sessionElapsed == nil { add(String(format: "← timer elapsed %.1f s (state %d)", value, heatState ?? -1)) }
            sessionElapsed = Double(value)
            elapsedAt = Date()
        case p.total:
            if payload == Self.infinity { sessionTotal = nil; return }
            guard let value = PeakProtocol.float(payload), (0...600).contains(value) else { return add("← timer: odd reply \(PeakProtocol.hex(payload))") }
            if sessionTotal != Double(value) { add(String(format: "← timer total %.1f s (state %d)", value, heatState ?? -1)) }
            sessionTotal = Double(value)
        case p.stealth:
            guard let byte = Array(payload).first, payload.count == 1 else { return add("← lights setting: odd reply \(PeakProtocol.hex(payload))") }
            lightsOff = byte != 0
            add("← Peak lights: \(byte != 0 ? "off (stealth)" : "on")")
            // Bring the Peak in line with the remembered choice, once per connection.
            if !lightPreferenceApplied {
                lightPreferenceApplied = true
                if let want = wantsLightsOff, want != (byte != 0) { enqueueLights(off: want) }
            }
        case p.profileTemp:
            if let value = PeakProtocol.float(payload) {
                profileTargetF = PeakProtocol.fahrenheit(fromCelsius: value)
                add("← profile 0 target: \(profileTargetF!)°F")
            }
        case p.profileTime:
            if let value = PeakProtocol.float(payload) {
                profileSeconds = Int(value.rounded())
                add("← profile 0 length: \(profileSeconds!) s")
            }
        default:
            add("← \(path): \(PeakProtocol.hex(payload))")
        }
    }

    // MARK: - State and log

    /// Starts or ends the session that keeps the app running with the wrist down.
    /// Every caller is on the main thread (see the note on the class).
    private func stayRunning(_ on: Bool) {
        MainActor.assumeIsolated {
            if on {
                if keepAwake == nil { keepAwake = KeepAwake { [weak self] text in self?.add(text) } }
                keepAwake?.start()
            } else {
                keepAwake?.stop()
            }
        }
    }

    private func dropLink(log: Bool) {
        pollTimer?.invalidate()
        pollTimer = nil
        ticker?.invalidate()
        ticker = nil
        central?.stopScan()
        if let peripheral, peripheral.state != .disconnected { central?.cancelPeripheralConnection(peripheral) }
        if log { add("Link dropped by the watch") }
        peripheral = nil
        command = nil
        reply = nil
        queue = []
        inflight = nil
        commandToken += 1
        seq = 0
        battery = nil
        chamberF = nil
        heatState = nil
        lightsOff = nil
        sessionElapsed = nil
        sessionTotal = nil
        activeSince = nil
    }

    private func set(_ stage: Stage, _ headline: String, _ hint: String) {
        self.stage = stage
        self.headline = headline
        self.hint = hint
    }

    private func fail(_ headline: String, hint: String) {
        generation += 1
        stayRunning(false)
        let reached = stage
        dropLink(log: false)
        set(.stopped, headline, hint)
        if verdict.isEmpty {
            verdict = "FAIL"
            add("RESULT: FAIL while \(Self.name(reached)). \(headline).")
        } else {
            add("Stopped: \(headline).")
        }
    }

    private func add(_ text: String) {
        let line = String(format: "%6.1f  ", Date().timeIntervalSince(started)) + text
        print(line)
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
        guard let logURL, let bytes = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: bytes)
        } else {
            try? bytes.write(to: logURL)
        }
    }

    // MARK: - Plain-words helpers

    /// What to do about an error that means "not paired", or nil for any other error.
    private static func pairingHint(for error: Error?) -> String? {
        guard let error = error as NSError? else { return nil }
        if error.domain == CBATTErrorDomain,
           [CBATTError.insufficientAuthentication.rawValue, CBATTError.insufficientEncryption.rawValue,
            CBATTError.insufficientAuthorization.rawValue].contains(error.code) {
            return "The Peak wants pairing. Hold its button about 7 s until it flashes blue, then try again."
        }
        if error.domain == CBErrorDomain {
            if error.code == CBError.peerRemovedPairingInformation.rawValue {
                return "The Peak has forgotten this watch. On the watch: Settings → Bluetooth → forget the Peak, then try again with the Peak flashing blue."
            }
            if error.code == CBError.encryptionTimedOut.rawValue {
                return "Pairing timed out. Hold the Peak's button about 7 s until it flashes blue, then try again."
            }
        }
        return nil
    }

    /// True for the three answers that mean "pair with me first".
    private static func wantsPairing(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == CBATTErrorDomain &&
            [CBATTError.insufficientAuthentication.rawValue, CBATTError.insufficientEncryption.rawValue,
             CBATTError.insufficientAuthorization.rawValue].contains(error.code)
    }

    private static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "no error given" }
        let domain = error.domain == CBATTErrorDomain ? "ATT" : error.domain == CBErrorDomain ? "CB" : error.domain
        return "\(domain) \(error.code): \(error.localizedDescription)"
    }

    private static func name(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "not allowed"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    private static func name(_ stage: Stage) -> String {
        switch stage {
        case .idle: return "idle"
        case .waitingForBluetooth: return "starting Bluetooth"
        case .scanning: return "scanning"
        case .connecting: return "connecting"
        case .discovering: return "reading services"
        case .unlocking: return "pairing and unlocking"
        case .unlocked: return "unlocked"
        case .stopped: return "stopped"
        }
    }

    private static func name(_ properties: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if properties.contains(.read) { parts.append("read") }
        if properties.contains(.write) { parts.append("write") }
        if properties.contains(.writeWithoutResponse) { parts.append("write-no-reply") }
        if properties.contains(.notify) { parts.append("notify") }
        if properties.contains(.indicate) { parts.append("indicate") }
        return parts.joined(separator: ",")
    }
}
