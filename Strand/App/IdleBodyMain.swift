import AppKit
import Combine
import Foundation

/// Idle Life: the headless entry point. This build has no windows, no menu bar item and no Dock icon. It
/// creates the engine (`AppModel`: Bluetooth, the store, scoring) and runs it; Idle Life drives it by name
/// and reads a small status file.
///
/// Commands (distributed notifications, posted by Idle Inbox):
///   co.inflect.idle-life.body.pair        scan for the WHOOP 4.0 and connect; remembered across launches
///   co.inflect.idle-life.body.sync        offload the strap's history now
///   co.inflect.idle-life.body.disconnect  drop the link and stop reconnecting until the next pair
///
/// Status: `idle-status.json` beside the database, rewritten every few seconds and on every link change.
@main
enum IdleBodyMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let helper = IdleBody()
        app.delegate = helper
        app.run()
    }
}

@MainActor
final class IdleBody: NSObject, NSApplicationDelegate {
    private static let pairedKey = "idleBodyPaired"
    private var model: AppModel!
    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private var watching = Set<AnyCancellable>()
    /// What Idle Life last asked for, shown in the status until the link settles.
    private var asked: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A windowless app is a candidate for App Nap, which would stall the sync timers.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "Keeping the strap connected and synced")
        PuffinExperiment.migrateContinuousHrvOvernightDefault()
        model = AppModel()

        let center = DistributedNotificationCenter.default()
        let listen: (String, @escaping @MainActor () -> Void) -> Void = { name, run in
            center.addObserver(forName: Notification.Name("co.inflect.idle-life.body." + name), object: nil, queue: .main) { _ in
                Task { @MainActor in run() }
            }
        }
        listen("pair") { [weak self] in self?.pair() }
        listen("sync") { [weak self] in self?.asked = "sync"; self?.model.ble.requestSync(.manual); self?.writeStatus() }
        listen("disconnect") { [weak self] in
            UserDefaults.standard.set(false, forKey: Self.pairedKey)
            self?.asked = nil; self?.model.disconnect(); self?.writeStatus()
        }

        model.live.$connected.sink { [weak self] _ in DispatchQueue.main.async { self?.writeStatus() } }.store(in: &watching)
        model.live.$bonded.sink { [weak self] _ in DispatchQueue.main.async { self?.writeStatus() } }.store(in: &watching)
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.writeStatus() }
        }
        // A strap paired before reconnects by itself once Bluetooth is up.
        if UserDefaults.standard.bool(forKey: Self.pairedKey) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.model.scan(model: .whoop4) }
        }
        writeStatus()
    }

    private func pair() {
        UserDefaults.standard.set(true, forKey: Self.pairedKey)
        asked = "pair"
        model.scan(model: .whoop4)
        writeStatus()
    }

    private func writeStatus() {
        guard let model, let path = try? StorePaths.defaultDatabasePath() else { return }
        let live = model.live
        if live.connected, asked == "pair" { asked = nil }
        var status: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "paired": UserDefaults.standard.bool(forKey: Self.pairedKey),
            "connected": live.connected,
            "bonded": live.bonded,
            "encrypted": live.encryptedBond,
            "worn": live.worn,
            "log": Array(live.log.suffix(8)),
        ]
        if let asked { status["asked"] = asked }
        if let hr = live.heartRate { status["heartRate"] = hr }
        if let pct = live.batteryPct { status["batteryPct"] = Int(pct.rounded()) }
        if let charging = live.charging { status["charging"] = charging }
        if let name = live.advertisingName { status["strap"] = name }
        if let fw = live.strapFirmware { status["firmware"] = fw }
        if let event = live.lastEvent { status["lastEvent"] = event }
        guard let data = try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]) else { return }
        let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("idle-status.json")
        try? data.write(to: url, options: .atomic)
    }
}
