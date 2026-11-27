import OSLog
import ServiceManagement
import SwiftUI
import WidgetKit

private let log = Logger(subsystem: "com.luca.Quota", category: "refresh")

@main enum Launcher {
    static func main() {
        if CommandLine.arguments.contains("--print-usage") { return printUsage() }
        if !QuotaModel.isDemo, handOffToRunningCopy() { return }
        QuotaApp.main()
    }

    /// A second copy (e.g. one dragged to the Desktop) would double refreshes and alerts.
    /// Reopen the copy that's already running, which shows its Settings, and exit.
    private static func handOffToRunningCopy() -> Bool {
        guard let id = Bundle.main.bundleIdentifier,
              let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: { $0 != .current && !$0.isTerminated }),
              let url = running.bundleURL else { return false }
        log.notice("Another copy is already running; handing off")
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in done.signal() }
        _ = done.wait(timeout: .now() + 5)
        return true
    }

    /// Diagnostic: runs one refresh with the app's real sources and prints the result. Never prints tokens.
    private static func printUsage() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let now = Date()
            var snapshot = WidgetSnapshot.empty
            for (provider, outcome) in [(ClaudeUsage.provider, await ClaudeSource.refresh(at: now)),
                                        (CodexUsage.provider, await CodexSource.refresh(at: now))] {
                if let notice = snapshot.apply(outcome, provider: provider, at: now) { print("\(provider): \(notice)") }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try! encoder.encode(snapshot.accounts), as: UTF8.self))
            done.signal()
        }
        done.wait()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI builds the menu-bar panel's content only on first click; start refreshing now.
        log.notice("Launched")
        _ = QuotaModel.shared
        if QuotaModel.isDemo {
            let arguments = CommandLine.arguments
            if arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
            (arguments.contains("--settings") ? AppWindow.settings : AppWindow.usage).show()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening Quota again from Finder, Spotlight, or the app launcher shows usage in a window.
    /// That's also the way in when the menu bar has no room for the icon (e.g. beside a notch).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppWindow.usage.show()
        return true
    }

    /// The widget links to quota://usage; quota://settings opens Settings.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.scheme == "quota" }) else { return }
        (url.host == "settings" ? AppWindow.settings : AppWindow.usage).show()
    }
}

/// Plain AppKit windows, so the delegate can show them from anywhere, including before the
/// menu-bar panel has ever been opened.
@MainActor final class AppWindow {
    static let usage = AppWindow(title: "Quota") { QuotaPanel(model: .shared) }
    static let settings = AppWindow(title: "Quota Settings") { SettingsView(model: .shared) }

    private let title: String
    private let makeController: () -> NSViewController
    private var window: NSWindow?

    init<Content: View>(title: String, content: @escaping () -> Content) {
        self.title = title
        makeController = { NSHostingController(rootView: content()) }
    }

    func show() {
        let window = window ?? {
            let window = NSWindow(contentViewController: makeController())
            window.title = title
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
            return window
        }()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Opening a window steals focus from whatever you were typing in; don't let those
        // keystrokes land in a text field.
        DispatchQueue.main.async { window.makeFirstResponder(nil) }
    }
}

@MainActor final class QuotaModel: ObservableObject {
    static let shared = QuotaModel()
    static let refreshInterval: TimeInterval = 300
    /// `--demo` (optionally `--dark`, `--settings`): made-up accounts, for screenshots. Never reads providers,
    /// saves, alerts, or switches.
    static let isDemo = CommandLine.arguments.contains("--demo")

    @Published private(set) var snapshot: WidgetSnapshot
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?
    /// Failures that couldn't be attributed to an account, keyed by provider.
    @Published private(set) var notices: [String: String] = [:]
    @Published private(set) var widgetConnected: Bool
    /// Claude accounts can be switched only when claude-swap supplied the latest reading.
    @Published private(set) var canSwitchClaude = false
    @Published private(set) var switchingTo: String?
    @Published private(set) var switchNote: SwitchNote?

    struct SwitchNote: Equatable {
        let text: String
        let isError: Bool
        let id = UUID()
    }

    let notifier = LimitNotifier()
    private let shared = try? SnapshotStore.shared()
    private let local = try? SnapshotStore.local()
    private var loop: Task<Void, Never>?
    private var refreshQueued = false

    private init() {
        if Self.isDemo {
            snapshot = .showcase(at: .now)
            widgetConnected = true
            canSwitchClaude = true
            lastRefresh = .now
            return
        }
        let saved = [shared, local].compactMap { try? $0?.read() }
        var loaded = saved.max { $0.generatedAt < $1.generatedAt } ?? .empty
        loaded.removeLegacyAccounts()
        snapshot = loaded
        widgetConnected = shared != nil
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(Self.refreshInterval))
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5)) // Let the network come back first.
                self?.refresh()
            }
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        guard !Self.isDemo else { lastRefresh = .now; return }
        isRefreshing = true
        log.notice("Refresh started")
        let started = ContinuousClock.now
        Task {
            async let claude = timed("Claude") { await ClaudeSource.refresh(at: .now) }
            async let codex = timed("Codex") { await CodexSource.refresh(at: .now) }
            let outcomes = await [(ClaudeUsage.provider, claude), (CodexUsage.provider, codex)]
            let now = Date()
            var next = snapshot
            for (provider, outcome) in outcomes {
                notices[provider] = next.apply(outcome, provider: provider, at: now)
            }
            if case .readings = outcomes[0].1 { canSwitchClaude = true } else { canSwitchClaude = false }
            save(next)
            notifier.evaluate(next)
            log.notice("Refresh finished in \(ContinuousClock.now - started, privacy: .public): \(next.accounts.count) accounts, \(self.notices.count) notices")
            lastRefresh = now
            isRefreshing = false
            if refreshQueued {
                refreshQueued = false
                refresh()
            }
        }
    }

    func switchClaude(to account: AccountSummary) {
        guard switchingTo == nil, !Self.isDemo else { return }
        switchingTo = account.id
        switchNote = nil
        log.notice("Switching Claude account")
        // Emails stay blurred in the panel, so the note names only aliases.
        let name = account.labelIsEmail ? "the selected account" : account.label
        Task {
            let note: SwitchNote
            do {
                try await ClaudeSwap.switchTo(account.id)
                // Show the new active account now; the refresh below confirms it.
                var next = snapshot
                for index in next.accounts.indices where next.accounts[index].provider == ClaudeUsage.provider {
                    next.accounts[index].isSignedIn = next.accounts[index].id == account.id
                }
                save(next)
                note = SwitchNote(text: "Switched to \(name). Running Claude Code sessions pick it up within about 30 seconds.", isError: false)
            } catch {
                log.error("Switching Claude account failed: \(error.localizedDescription, privacy: .public)")
                note = SwitchNote(text: "Couldn't switch to \(name): \(error.localizedDescription)", isError: true)
            }
            switchNote = note
            switchingTo = nil
            if isRefreshing { refreshQueued = true } else { refresh() }
            if !note.isError {
                try? await Task.sleep(for: .seconds(8))
                if switchNote == note { switchNote = nil }
            }
        }
    }

    private nonisolated func timed(_ provider: String, _ read: () async -> RefreshOutcome) async -> RefreshOutcome {
        let started = ContinuousClock.now
        let outcome = await read()
        log.notice("\(provider, privacy: .public) read took \(ContinuousClock.now - started, privacy: .public)")
        return outcome
    }

    func refreshIfStale() {
        if Date.now.timeIntervalSince(lastRefresh ?? .distantPast) > 60 { refresh() }
    }

    func forget(_ account: AccountSummary) {
        var next = snapshot
        next.forget(account.id)
        save(next)
    }

    private func save(_ next: WidgetSnapshot) {
        guard !Self.isDemo else { snapshot = next; return }
        let changed = next.accounts != snapshot.accounts
        snapshot = next
        do { try local?.write(next) } catch { log.error("Saving snapshot failed: \(error)") }
        do {
            try shared?.write(next)
            widgetConnected = shared != nil
        } catch {
            widgetConnected = false
            log.error("Sharing snapshot with the widget failed: \(error)")
        }
        if changed { WidgetCenter.shared.reloadAllTimelines() }
    }
}

extension WidgetSnapshot {
    /// What `--demo` shows: two Claude accounts (one switchable via claude-swap) and Codex.
    static func showcase(at now: Date) -> Self {
        func window(_ id: String, _ label: String, _ used: Double, resetsIn seconds: TimeInterval) -> UsageWindow {
            UsageWindow(id: id, label: label, percentUsed: used, resetsAt: now.addingTimeInterval(seconds))
        }
        return Self(generatedAt: now, accounts: [
            AccountSummary(id: "claude:you@example.com|personal", label: "you@example.com", provider: ClaudeUsage.provider, plan: "Max",
                           windows: [window("session", "Session", 38, resetsIn: 8_040),
                                     window("weekly_all", "Weekly", 61, resetsIn: 280_000),
                                     window("weekly_scoped:Fable", "Weekly · Fable", 84, resetsIn: 280_000)],
                           lastSuccessfulFetch: now, isSignedIn: true),
            AccountSummary(id: "claude:work@example.com|work", label: "work", provider: ClaudeUsage.provider, plan: "Max",
                           windows: [window("session", "Session", 93, resetsIn: 2_820),
                                     window("weekly_all", "Weekly", 47, resetsIn: 450_000)],
                           lastSuccessfulFetch: now, isSignedIn: false),
            AccountSummary(id: "codex:demo", label: "you@example.com", provider: CodexUsage.provider, plan: "Pro",
                           windows: [window("primary", "Session", 12, resetsIn: 14_520),
                                     window("secondary", "Weekly", 46, resetsIn: 390_000)],
                           lastSuccessfulFetch: now, isSignedIn: true),
        ], isDemo: true)
    }
}

struct QuotaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var model = QuotaModel.shared

    var body: some Scene {
        MenuBarExtra("Quota", systemImage: "gauge.with.dots.needle.33percent") {
            QuotaPanel(model: model)
        }.menuBarExtraStyle(.window)
    }
}

// MARK: - Menu-bar panel

struct QuotaPanel: View {
    @ObservedObject var model: QuotaModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quota").font(.title3.weight(.semibold))
                    Group {
                        if model.isRefreshing { Text("Refreshing…") }
                        else if let last = model.lastRefresh { Text("Updated \(last, style: .relative) ago") }
                        else { Text(" ") }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: model.refresh) { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(model.isRefreshing)
                    .help("Refresh now").accessibilityLabel("Refresh now")
                Menu {
                    Button("Settings…") { AppWindow.settings.show() }
                    Divider()
                    Button("Quit Quota") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Quota actions")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)

            Divider()
            if model.snapshot.accounts.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.33percent").font(.largeTitle).foregroundStyle(.secondary)
                    Text(model.isRefreshing ? "Looking for accounts…" : "No accounts yet").font(.headline)
                    Text("Sign in to Claude Code or the Codex CLI. Quota picks up whichever account is signed in.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(24)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 10) {
                        ForEach(model.snapshot.accounts) { account in
                            let switchable = model.canSwitchClaude && account.provider == ClaudeUsage.provider && !account.isSignedIn
                            AccountCard(account: account, now: context.date,
                                        onSwitch: switchable ? { model.switchClaude(to: account) } : nil,
                                        isSwitching: model.switchingTo == account.id,
                                        switchDisabled: model.switchingTo != nil)
                                .contextMenu {
                                    if switchable {
                                        Button("Switch Claude Code to This Account") { model.switchClaude(to: account) }
                                            .disabled(model.switchingTo != nil)
                                    }
                                    Button("Forget This Account") { model.forget(account) }
                                }
                        }
                    }.padding(12)
                }
            }
            if let note = model.switchNote {
                Label(note.text, systemImage: note.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(note.isError ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            ForEach(model.notices.sorted(by: { $0.key < $1.key }), id: \.key) { provider, message in
                Label("\(provider): \(message)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
        .frame(width: 360)
        .onAppear(perform: model.refreshIfStale)
    }
}

private struct AccountCard: View {
    let account: AccountSummary
    let now: Date
    /// Present for Claude accounts claude-swap can make active.
    var onSwitch: (() -> Void)?
    var isSwitching = false
    var switchDisabled = false
    /// Emails stay blurred until clicked, and blur again when the panel closes.
    @State private var showsEmail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: account.provider == ClaudeUsage.provider ? "sparkle" : "terminal")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    if account.labelIsEmail {
                        Text(account.label).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            .blur(radius: showsEmail ? 0 : 5)
                            .animation(.easeOut(duration: 0.15), value: showsEmail)
                            .contentShape(Rectangle())
                            .onTapGesture { showsEmail.toggle() }
                            .help(showsEmail ? "Click to hide email" : "Click to show email")
                    } else {
                        Text(account.label).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    }
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if account.isSignedIn {
                    Circle().fill(.green).frame(width: 7, height: 7).help("Signed in now").accessibilityLabel("Signed in")
                } else if isSwitching {
                    ProgressView().controlSize(.small).accessibilityLabel("Switching")
                } else if let onSwitch {
                    Button("Switch", action: onSwitch)
                        .controlSize(.small).disabled(switchDisabled)
                        .help("Make this the account Claude Code uses")
                        .accessibilityLabel("Switch Claude Code to \(account.label)")
                }
            }
            if account.windows.isEmpty, account.problem == nil {
                Text("No limits reported").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(account.windows) { window in
                UsageRow(window: window, isStale: account.isStale(window, at: now), now: now)
            }
            if let problem = account.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .opacity(account.isSignedIn ? 1 : 0.75)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .onDisappear { showsEmail = false }
    }

    private var subtitle: String {
        let parts = [account.provider, account.plan].compactMap { $0 }.joined(separator: " · ")
        guard !account.isSignedIn else { return parts }
        guard let fetched = account.lastSuccessfulFetch else { return parts + " · signed out" }
        // claude-swap keeps inactive accounts fresh; only call out readings that have aged.
        guard now.timeIntervalSince(fetched) > 600 else { return parts }
        return parts + " · updated " + fetched.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}

private struct UsageRow: View {
    let window: UsageWindow
    let isStale: Bool
    let now: Date

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(window.label).foregroundStyle(.secondary)
                Spacer()
                if isStale {
                    Text("Reset since last reading").foregroundStyle(.secondary)
                } else {
                    if let reset = window.resetsAt {
                        Text(resetText(reset, now: now)).foregroundStyle(.tertiary)
                    } else if window.isIdle {
                        Text("Not started").foregroundStyle(.tertiary)
                    }
                    Text(window.percentUsed.map { "\(Int($0.rounded()))%" } ?? "—")
                        .monospacedDigit().fontWeight(.semibold).frame(minWidth: 34, alignment: .trailing)
                }
            }.font(.caption)
            UsageBar(fraction: isStale ? 0 : (window.percentUsed ?? 0) / 100)
        }
        .accessibilityElement(children: .combine)
    }
}

struct UsageBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(.quaternary).overlay(alignment: .leading) {
                Capsule().fill(usageColor(fraction)).frame(width: geometry.size.width * min(max(fraction, 0), 1))
            }
        }.frame(height: 5)
    }
}

func usageColor(_ fraction: Double) -> Color {
    fraction >= 0.9 ? .red : fraction >= 0.7 ? .orange : .accentColor
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var model: QuotaModel
    @AppStorage(CodexSource.pathKey) private var codexPath = ""
    @AppStorage(LimitNotifier.enabledKey) private var alertsEnabled = true
    @AppStorage(LimitNotifier.thresholdKey) private var alertThreshold = LimitAlerts.defaultThreshold
    @State private var notificationsOff = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Label("Quota lives in the menu bar. If its icon is hidden (for example behind the notch), open Quota from Spotlight to see your usage in a window.",
                      systemImage: "gauge.with.dots.needle.33percent")
                    .foregroundStyle(.secondary)
                Toggle("Open Quota at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch {
                            loginError = error.localizedDescription
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }
            Section("Alerts") {
                Toggle("Notify when a limit reaches", isOn: $alertsEnabled)
                Picker("Threshold", selection: $alertThreshold) {
                    ForEach([75.0, 80, 85, 90, 95], id: \.self) { Text("\(Int($0))%").tag($0) }
                }.disabled(!alertsEnabled)
                HStack {
                    Text("Once per limit (session, weekly, or per-model like Fable), then again after it resets.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Send Test") { Task { notificationsOff = await !model.notifier.sendTest() } }
                }
                if notificationsOff {
                    HStack {
                        Label("Notifications are off for Quota", systemImage: "bell.slash.fill").foregroundStyle(.orange)
                        Spacer()
                        Button("Open Notification Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                    }
                }
            }
            Section("Claude") {
                Text("With claude-swap installed, shows every account it manages. Otherwise reads whichever account Claude Code is signed in to, and switched-away accounts keep their last reading. Quota never refreshes, copies, or stores a login.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Codex") {
                TextField("Codex CLI path", text: $codexPath, prompt: Text("Detected automatically"))
                if !codexPath.isEmpty, !FileManager.default.isExecutableFile(atPath: (codexPath as NSString).expandingTildeInPath) {
                    Label("No program at this path. Clear it to detect Codex automatically.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                Text("Uses the Codex CLI's app-server to read the signed-in account's limits. Leave the path empty to detect it from your login shell.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Desktop widget") {
                Label(model.widgetConnected ? "Sharing data with the widget" : "Unavailable: this build isn't signed with your team, so the widget can't read Quota's data. The menu-bar panel still works.",
                      systemImage: model.widgetConnected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(model.widgetConnected ? .green : .orange)
            }
            Section {
                HStack {
                    if let last = model.lastRefresh {
                        Text("Last refreshed \(last, style: .relative) ago").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Refresh Now", action: model.refresh).disabled(model.isRefreshing)
                }
            } footer: {
                Text("Refreshes every \(Int(QuotaModel.refreshInterval / 60)) minutes, when you open the panel, and after waking from sleep.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { notificationsOff = await model.notifier.isDenied() }
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
