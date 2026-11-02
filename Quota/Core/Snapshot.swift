import Foundation
import Security

struct UsageWindow: Codable, Identifiable, Equatable {
    let id: String
    let label: String
    let percentUsed: Double?
    let resetsAt: Date?
}

extension UsageWindow {
    /// The API reports no reset while a window has no usage in it: the timer starts with the
    /// first message, not on a schedule.
    var isIdle: Bool { resetsAt == nil && (percentUsed ?? 0) == 0 }
}

struct AccountSummary: Codable, Identifiable, Equatable {
    /// Provider-qualified identity that every source for the provider agrees on,
    /// e.g. "claude:<email>|<organization uuid>". Never a claude-swap slot number.
    let id: String
    var label: String
    let provider: String
    var plan: String?
    var windows: [UsageWindow]
    var lastSuccessfulFetch: Date?
    /// False when another account (or nobody) is signed in; windows are then the last reading.
    var isSignedIn: Bool
    /// Most recent refresh failure. Earlier windows are kept rather than replaced with zeros.
    var problem: String?
}

extension AccountSummary {
    /// Emails are blurred on screen until clicked; claude-swap aliases stay readable.
    var labelIsEmail: Bool { label.contains("@") }

    /// A window whose reset passed after the reading no longer reflects current usage.
    func isStale(_ window: UsageWindow, at date: Date = .now) -> Bool {
        guard let resetsAt = window.resetsAt else { return false }
        return resetsAt <= date && (lastSuccessfulFetch ?? .distantPast) < resetsAt
    }
}

/// "in 1h 32m" within a day, otherwise the weekday and time, e.g. "Thu 11:17 AM".
func resetText(_ date: Date, now: Date) -> String {
    let seconds = Int(date.timeIntervalSince(now))
    guard seconds > 0 else { return "now" }
    guard seconds < 86_400 else { return date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
    let hours = seconds / 3_600, minutes = seconds % 3_600 / 60
    return hours > 0 ? "in \(hours)h \(minutes)m" : "in \(max(minutes, 1))m"
}

struct WidgetSnapshot: Codable, Equatable {
    static let currentSchema = 2

    var schemaVersion = currentSchema
    var generatedAt: Date
    var accounts: [AccountSummary]
    var isDemo = false

    static let empty = Self(generatedAt: .distantPast, accounts: [])

    static func demo() -> Self {
        // Fixed measurements make previews and screenshots repeatable.
        let measured = Date(timeIntervalSince1970: 1_789_776_000)
        return Self(generatedAt: measured, accounts: (0..<3).map { index in
            AccountSummary(id: "demo:\(index)",
                label: ["Personal", "Work", "Codex"][index],
                provider: index == 2 ? "Codex" : "Claude", plan: index == 2 ? "Pro" : "Max",
                windows: [UsageWindow(id: "session", label: "Session", percentUsed: [24.0, 68, 41][index], resetsAt: measured.addingTimeInterval(18_000)),
                          UsageWindow(id: "weekly", label: "Weekly", percentUsed: [53.0, 19, 72][index], resetsAt: measured.addingTimeInterval(604_800))],
                lastSuccessfulFetch: measured, isSignedIn: index != 1)
        }, isDemo: true)
    }

    func validate() throws {
        guard schemaVersion == Self.currentSchema, generatedAt.timeIntervalSince1970.isFinite,
              Set(accounts.map(\.id)).count == accounts.count else { throw SnapshotError.invalid }
        for account in accounts {
            guard Set(account.windows.map(\.id)).count == account.windows.count else { throw SnapshotError.invalid }
            if let date = account.lastSuccessfulFetch, !date.timeIntervalSince1970.isFinite {
                throw SnapshotError.invalid
            }
            for window in account.windows {
                if let value = window.percentUsed, !value.isFinite || !(0...100).contains(value) { throw SnapshotError.invalid }
                if let date = window.resetsAt, !date.timeIntervalSince1970.isFinite { throw SnapshotError.invalid }
            }
        }
    }
}

/// Result of reading one provider.
enum RefreshOutcome: Equatable {
    /// The signed-in account.
    case reading(AccountSummary)
    /// Every account a multi-account source (claude-swap) knows; `isSignedIn` marks the active one.
    case readings([AccountSummary])
    case signedOut
    /// The account is included when its identity is known without a successful read.
    case failed(AccountSummary?, String)
}

extension WidgetSnapshot {
    /// Applies one provider refresh. Accounts the refresh doesn't mention keep their last
    /// reading and are marked signed out. Returns a message for failures that could not
    /// be attributed to an account.
    @discardableResult
    mutating func apply(_ outcome: RefreshOutcome, provider: String, at date: Date) -> String? {
        generatedAt = date
        var incoming: [AccountSummary]
        switch outcome {
        case .reading(let account): incoming = [account]
        case .readings(let list): incoming = list
        case .signedOut: incoming = []
        // Unknown who is signed in; leave every card as it was.
        case .failed(nil, let message): return message
        case .failed(let account?, let message):
            incoming = [account]
            incoming[0].problem = message
            incoming[0].windows = []
        }
        let signedIn = Set(incoming.filter(\.isSignedIn).map(\.id))
        for index in accounts.indices where accounts[index].provider == provider {
            accounts[index].isSignedIn = signedIn.contains(accounts[index].id)
        }
        for var next in incoming {
            guard let index = accounts.firstIndex(where: { $0.id == next.id }) else {
                // Keep each provider's cards together.
                let position = accounts.lastIndex { $0.provider == next.provider }.map { $0 + 1 } ?? accounts.endIndex
                accounts.insert(next, at: position)
                continue
            }
            let previous = accounts[index]
            if next.windows.isEmpty, next.problem != nil {
                // A failed read keeps the last good reading.
                next.windows = previous.windows
                next.lastSuccessfulFetch = previous.lastSuccessfulFetch
            }
            next.plan = next.plan ?? previous.plan
            accounts[index] = next
        }
        return nil
    }

    mutating func forget(_ id: String) { accounts.removeAll { $0.id == id } }

    /// Before 2026-10-01 Claude cards were keyed by account UUID. No source produces those
    /// IDs anymore, so they would linger as duplicates of the email-keyed cards.
    mutating func removeLegacyAccounts() {
        accounts.removeAll { $0.provider == "Claude" && !$0.id.contains("@") }
    }
}

enum SnapshotError: Error { case unavailableContainer, invalid }

struct SnapshotStore {
    let directory: URL
    static let maximumBytes = 256_000

    /// App Group container shared with the widget. Requires a team-signed build.
    static func shared() throws -> Self {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "QuotaAppGroup") as? String,
              !group.isEmpty, !group.hasPrefix("."), !group.contains("$("), isEntitled(to: group),
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw SnapshotError.unavailableContainer }
        return Self(directory: directory)
    }

    /// Without the entitlement (e.g. an unsigned build), touching the container makes macOS
    /// ask the user for access to "data from other apps" and blocks the caller until they answer.
    private static func isEntitled(to group: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String]
        else { return false }
        return groups.contains(group)
    }

    /// App-private copy so the menu-bar panel works even when the widget container is unavailable.
    static func local() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return Self(directory: support.appendingPathComponent("Quota", isDirectory: true))
    }

    func write(_ snapshot: WidgetSnapshot) throws {
        try snapshot.validate()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maximumBytes else { throw SnapshotError.invalid }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("snapshot.json"), options: .atomic)
    }

    func read() throws -> WidgetSnapshot {
        let file = directory.appendingPathComponent("snapshot.json")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard data.count <= Self.maximumBytes else { throw SnapshotError.invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(WidgetSnapshot.self, from: data)
        try snapshot.validate()
        return snapshot
    }
}
