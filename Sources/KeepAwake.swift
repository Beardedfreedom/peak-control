import WatchKit

/// Keeps the app running while the wrist is down, for the length of one test run.
///
/// Without it watchOS suspends the app, and its Bluetooth work with it, as soon as the screen
/// sleeps. The second on-watch run showed exactly that: a 20-second timer took 41 seconds.
/// This uses an extended runtime session (the "self-care" kind, declared in project.yml),
/// which needs no Health permission, unlike a workout session.
@MainActor
final class KeepAwake: NSObject, @preconcurrency WKExtendedRuntimeSessionDelegate {
    private var session: WKExtendedRuntimeSession?
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    func start() {
        if let session, session.state == .running || session.state == .scheduled { return }
        let fresh = WKExtendedRuntimeSession()
        fresh.delegate = self
        fresh.start()
        session = fresh
    }

    func stop() {
        session?.invalidate()
        session = nil
    }

    func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        log("Keep-running session started: the test continues with the wrist down")
    }

    func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        log("Keep-running session is about to expire")
    }

    func extendedRuntimeSession(_ extendedRuntimeSession: WKExtendedRuntimeSession,
                                didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason, error: Error?) {
        let why = error.map { " (\(($0 as NSError).domain) \(($0 as NSError).code): \($0.localizedDescription))" } ?? ""
        log("Keep-running session ended, reason \(reason.rawValue)\(why)")
        if session === extendedRuntimeSession { session = nil }
    }
}
