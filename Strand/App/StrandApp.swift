import SwiftUI
import StrandDesign
import UserNotifications

@main
struct StrandApp: App {
    init() {
        // #1008: pin the pre-change Overnight-only default for existing installs before
        // anything reads it. Idempotent; a no-op on fresh installs and after the first launch.
        PuffinExperiment.migrateContinuousHrvOvernightDefault()
        #if DEBUG
        // DEBUG-only promo-screenshot harness: when launched with `--demo-hour <Int>`, pin the Today
        // screen to that hour's day-cycle scene + a plausible per-hour stat frame. Runs synchronously
        // here, before the first Today render. No-op (active stays nil) when the arg is absent, so
        // Release is unaffected (whole harness is `#if DEBUG`). See DemoDayHarness.swift.
        DemoDayHarness.applyLaunchArgsIfNeeded()
        // DEBUG-only sync harness: `--demo-sync` drives the Today header's charge→sync control with a
        // synthetic battery + a looping sync signal, so the morph is watchable with no strap paired.
        // No-op (active stays false) when the arg is absent. See DemoSyncHarness.swift.
        DemoSyncHarness.applyLaunchArgsIfNeeded()
        #endif
        // Foreground presentation: without a delegate, macOS suppresses a notification's banner while the
        // app is frontmost, so a reminder tested with NOOP open would show nothing. Mirrors iOS.
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared
        // K5: tapping a scheduled morning-brief notification routes to Coach via the shared NavRouter.
        let router = NavRouter()
        _router = StateObject(wrappedValue: router)
        NotificationPresenter.shared.onCoachBriefTapped = { [weak router] in router?.openCoach() }
    }

    /// Idle Life: this build is a background helper (LSUIElement). It launches with no window; the strap
    /// console opens when Idle Life asks (`open -a "Idle Body"`), or at launch with `--show`.
    @NSApplicationDelegateAdaptor(IdleBodyDelegate.self) private var idleBody
    @StateObject private var model = AppModel()
    /// Shared cross-screen navigation hook (e.g. Live → Devices). The macOS shell (`RootView`)
    /// observes it and drives the sidebar selection.
    @StateObject private var router: NavRouter
    /// #267: drives a foreground sync kick when the window becomes active (no scenePhase hook
    /// existed on macOS before this).
    @Environment(\.scenePhase) private var scenePhase
    /// Appearance preference (System/Light/Dark). Default follows the OS; the Settings picker writes it.
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    /// Chart data-colour style (Titanium / Classic throwback). Re-colours gauges + charts.
    @AppStorage(ChartStyle.storageKey) private var chartStyleRaw = ChartStyle.titanium.rawValue
    /// Chrome accent colour (mint / WHOOP blue / custom). Chrome only — never the data colour worlds.
    @AppStorage(AccentColor.storageKey) private var accentRaw = AccentColor.mint.rawValue
    @AppStorage(AccentColor.customHexKey) private var accentCustomHex = AccentColor.defaultCustomHex

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.ble)   // #334: Today pull-to-sync reads BLEManager (no HR churn)
                .environmentObject(model.live)
                .environmentObject(model.repo)
                .environmentObject(model.profile)
                .environmentObject(model.behavior)
                .environmentObject(model.intelligence)
                .environmentObject(model.coach)
                .environmentObject(router)
                .environmentObject(UpdateStore.shared)
                // v5 L3: the shared stress check-in nudge surface, so the Breathe screen's passive
                // card observes the SAME instance the central detector (AppModel.evaluateStress) posts to.
                .environment(\.stressNudgeCenter, model.stressNudgeCenter)
                .frame(minWidth: 1000, minHeight: 700)
                .preferredColorScheme(AppearanceMode.resolve(appearanceRaw).colorScheme)
                // Keep date/number words on the same bundle language as every localized string. A pending
                // Settings change intentionally becomes active only after the documented reopen.
                .environment(\.locale, AppLanguage.activeLocale)
                .chartStyle(chartStyleRaw)
                .noopAccent(accentRaw, customHex: accentCustomHex)
                // Dynamic Type now scales the prose/label roles (StrandFont). Cap the upper end so the
                // fixed-geometry tiles/gauges stay legible at the largest accessibility sizes rather than
                // clipping; the common Larger-Text range still scales fully.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                // #267: pull a reasonably fresh sync when the window comes to the foreground rather than
                // waiting for the 900s periodic timer or an incidental reconnect. Floored at 90s and never
                // clock/empty-streak-suppressed (BackfillPolicy.shouldRun's .foreground case), so this is
                // a safe no-op on rapid re-focusing. Mirrors the iOS scenePhase == .active handler.
                // Single-param form (not the two-param `{ _, phase in }`) — that overload needs macOS 14,
                // this target is macOS 13.
                .onChange(of: scenePhase) { phase in
                    if phase == .active { model.ble.requestSync(.foreground) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 820)

        // Menu-bar extra: glanceable live HR + a compact popover.
        // Idle Life: no menu bar item of its own; Idle Inbox is the menu bar.
        MenuBarExtra(isInserted: .constant(false)) {
            MenuBarContent()
                .environmentObject(model)
                .environmentObject(model.repo)
                .environmentObject(model.live)
                .environment(\.locale, AppLanguage.activeLocale)
        } label: {
            MenuBarLabel()
                .environmentObject(model)
                .environmentObject(model.repo)
                .environmentObject(model.live)
                .environment(\.locale, AppLanguage.activeLocale)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Idle Life: keeps the helper windowless until asked, and awake while hidden so the strap keeps syncing.
final class IdleBodyDelegate: NSObject, NSApplicationDelegate {
    private var activity: NSObjectProtocol?
    /// The strap console is the WindowGroup's window. SwiftUI may create it a moment after launch (later
    /// still when the app is launched hidden), so it is looked up when needed rather than captured once.
    private var console: NSWindow? { NSApp.windows.first(where: { $0.canBecomeMain }) }
    private var wantsConsole = CommandLine.arguments.contains("--show")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A hidden app with no window is a candidate for App Nap, which would stall the sync timers.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Keeping the strap connected and synced")
        if wantsConsole { showConsole() } else { hideConsoleWhenItAppears(tries: 20) }
    }

    /// Takes the launch window off screen as soon as it exists, unless the console was asked for meanwhile.
    private func hideConsoleWhenItAppears(tries: Int) {
        guard !wantsConsole, tries > 0 else { return }
        if let window = console {
            window.isReleasedWhenClosed = false   // closing the console only hides it
            window.orderOut(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.hideConsoleWhenItAppears(tries: tries - 1) }
    }

    private func showConsole() {
        wantsConsole = true
        // An app launched hidden is still un-hiding when asked; order the console front again once it has.
        for delay in [0.0, 0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                NSApp.unhide(nil)
                NSApp.activate(ignoringOtherApps: true)
                guard let window = self?.console else { return }
                window.isReleasedWhenClosed = false
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// `open -a "Idle Body"` while running: bring the console forward.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let exists = console != nil
        showConsole()
        return !exists   // none yet: let SwiftUI make one
    }
}
