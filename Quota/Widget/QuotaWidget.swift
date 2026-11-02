import AppIntents
import SwiftUI
import WidgetKit

struct QuotaEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    /// Accounts whose email has been clicked to show; the rest stay blurred.
    var shownEmails: Set<String> = ShowEmailIntent.shown
}

/// Clicking a blurred email shows it; clicking it again hides it.
struct ShowEmailIntent: AppIntent {
    static var title: LocalizedStringResource = "Show or Hide Email"
    static var isDiscoverable = false
    private static let key = "shownEmails"
    static var shown: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }

    @Parameter(title: "Account") var accountID: String

    init() {}
    init(accountID: String) { self.accountID = accountID }

    func perform() async throws -> some IntentResult {
        var shown = Self.shown
        if shown.remove(accountID) == nil { shown.insert(accountID) }
        UserDefaults.standard.set(Array(shown), forKey: Self.key)
        return .result()
    }
}

struct QuotaProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry { QuotaEntry(date: .now, snapshot: .demo()) }
    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        completion(QuotaEntry(date: .now, snapshot: context.isPreview ? .demo() : cached()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        // The app reloads timelines when readings change. Between reloads, re-render for
        // countdowns and at each upcoming reset so passed windows stop showing old usage.
        let now = Date()
        let snapshot = cached()
        let horizon = now.addingTimeInterval(3_600)
        let resets = (snapshot?.accounts ?? []).flatMap(\.windows).compactMap(\.resetsAt).filter { $0 > now && $0 < horizon }
        let dates = (Array(stride(from: now, to: horizon, by: 900)) + resets).sorted()
        completion(Timeline(entries: dates.map { QuotaEntry(date: $0, snapshot: snapshot) }, policy: .after(horizon)))
    }
    private func cached() -> WidgetSnapshot? { try? SnapshotStore.shared().read() }
}

struct QuotaWidgetView: View {
    let entry: QuotaEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Quota").font(.headline)
                Spacer()
                if entry.snapshot?.isDemo == true { Text("DEMO").font(.caption.bold()) }
            }
            if let snapshot = entry.snapshot, !snapshot.accounts.isEmpty {
                ForEach(snapshot.accounts.prefix(4)) { account in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            if account.isSignedIn { Circle().fill(.green).frame(width: 6, height: 6) }
                            if account.labelIsEmail {
                                Button(intent: ShowEmailIntent(accountID: account.id)) { label(account) }
                                    .buttonStyle(.plain)
                                    .blur(radius: entry.shownEmails.contains(account.id) ? 0 : 5)
                            } else {
                                label(account)
                            }
                            Spacer(minLength: 4)
                            Text(status(account)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        ForEach(account.windows.prefix(3)) { window in
                            WindowRow(window: window, isStale: account.isStale(window, at: entry.date), now: entry.date)
                        }
                    }
                    .opacity(account.isSignedIn ? 1 : 0.75)
                }
                Spacer(minLength: 0)
            } else {
                Spacer()
                Text("No usage yet").font(.headline)
                Text("Open Quota from the menu bar and sign in to Claude Code or Codex.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .containerBackground(.background, for: .widget)
        .widgetURL(URL(string: "quota://usage"))
    }

    private func label(_ account: AccountSummary) -> some View {
        Text(account.label).font(.subheadline.bold()).lineLimit(1).truncationMode(.middle)
    }

    private func status(_ account: AccountSummary) -> String {
        if account.problem != nil { return "needs attention" }
        guard let fetched = account.lastSuccessfulFetch else { return account.isSignedIn ? account.plan ?? account.provider : "signed out" }
        if entry.snapshot?.isDemo == true || entry.date.timeIntervalSince(fetched) <= 600 { return account.plan ?? account.provider }
        return "updated " + fetched.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}

private struct WindowRow: View {
    let window: UsageWindow
    let isStale: Bool
    let now: Date

    var body: some View {
        HStack(spacing: 6) {
            Text(window.label).frame(width: 74, alignment: .leading).lineLimit(1)
            if isStale {
                Text("Reset since last reading").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                let fraction = (window.percentUsed ?? 0) / 100
                ProgressView(value: min(max(fraction, 0), 1)).tint(fraction >= 0.9 ? .red : fraction >= 0.7 ? .orange : .accentColor)
                Text(window.percentUsed.map { "\(Int($0.rounded()))%" } ?? "—")
                    .monospacedDigit().frame(width: 34, alignment: .trailing)
                if let reset = window.resetsAt {
                    Text(resetText(reset, now: now)).foregroundStyle(.secondary).frame(width: 76, alignment: .trailing).lineLimit(1)
                } else if window.isIdle {
                    Text("Not started").foregroundStyle(.secondary).frame(width: 76, alignment: .trailing).lineLimit(1)
                }
            }
        }.font(.caption)
    }
}

@main struct QuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "QuotaWidget", provider: QuotaProvider()) { entry in QuotaWidgetView(entry: entry) }
            .configurationDisplayName("Quota")
            .description("Claude and Codex plan usage from the Quota menu-bar app.")
            .supportedFamilies([.systemLarge])
    }
}
