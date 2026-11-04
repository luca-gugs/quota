import Foundation

@main struct SnapshotTests {
    static func main() throws {
        try storeTests()
        try refreshTests()
        try claudeParsingTests()
        try claudeSwapTests()
        try codexParsingTests()
        alertTests()
        print("PASS: store round-trip/validation/corruption, account switching and failure attribution, reset staleness, Claude, claude-swap, and Codex parsing, reset text, limit alerts")
    }

    static func rejected(_ operation: () throws -> Void) -> Bool {
        do { try operation(); return false } catch { return true }
    }

    static func account(_ id: String, provider: String = "Claude", percent: Double? = 10, fetched: Date? = Date(timeIntervalSince1970: 1_000)) -> AccountSummary {
        AccountSummary(id: id, label: id, provider: provider, plan: nil,
                       windows: [.init(id: "session", label: "Session", percentUsed: percent, resetsAt: Date(timeIntervalSince1970: 2_000))],
                       lastSuccessfulFetch: fetched, isSignedIn: true)
    }

    static func storeTests() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)
        let file = directory.appendingPathComponent("snapshot.json")
        precondition(rejected { _ = try store.read() }, "Missing cache must not become demo data")
        precondition(WidgetSnapshot.demo() == .demo(), "Fixtures must be deterministic")
        try store.write(.demo())
        precondition((try? store.read()) == .demo(), "Round-trip must preserve accounts and timestamps")

        var invalid = WidgetSnapshot.demo()
        invalid.schemaVersion = 1
        precondition(rejected { try store.write(invalid) }, "Older schema must be rejected")
        precondition((try? store.read()) == .demo(), "Rejected write must preserve previous data")
        for value in [-1.0, 101, .infinity, .nan] {
            precondition(rejected { try store.write(.init(generatedAt: .now, accounts: [account("a", percent: value)])) })
        }
        precondition(rejected { try store.write(.init(generatedAt: .now, accounts: [account("a"), account("a")])) }, "Duplicate identities")
        precondition(rejected { try store.write(.init(generatedAt: .now, accounts: [account("a", fetched: Date(timeIntervalSince1970: .infinity))])) })
        var oversized = account("big")
        oversized.label = String(repeating: "x", count: SnapshotStore.maximumBytes)
        precondition(rejected { try store.write(.init(generatedAt: .now, accounts: [oversized])) })
        precondition((try? store.read()) == .demo(), "Oversized write must preserve previous data")

        let missing = WidgetSnapshot(generatedAt: Date(timeIntervalSince1970: 5), accounts: [account("a", percent: nil)])
        try store.write(missing)
        precondition((try? store.read())?.accounts[0].windows[0].percentUsed == nil)
        var additive = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        additive["futureField"] = ["ignored": true]
        try JSONSerialization.data(withJSONObject: additive).write(to: file, options: .atomic)
        precondition((try? store.read()) == missing, "Unknown additive fields must not break known data")
        try Data(repeating: 32, count: SnapshotStore.maximumBytes + 1).write(to: file)
        precondition(rejected { _ = try store.read() }, "Oversized snapshot must be rejected")
        try Data("broken".utf8).write(to: file)
        precondition(rejected { _ = try store.read() }, "Corrupt cache must not produce usage")
    }

    static func refreshTests() throws {
        let t = Date(timeIntervalSince1970: 1_500)
        var snapshot = WidgetSnapshot.empty
        snapshot.apply(.reading(account("codex:x", provider: "Codex")), provider: "Codex", at: t)
        snapshot.apply(.reading(account("claude:a", percent: 40)), provider: "Claude", at: t)
        precondition(snapshot.accounts.map(\.id) == ["codex:x", "claude:a"])

        // Switching Claude accounts keeps A's last reading and marks it signed out.
        snapshot.apply(.reading(account("claude:b", percent: 5)), provider: "Claude", at: t)
        let a = snapshot.accounts.first { $0.id == "claude:a" }!
        precondition(!a.isSignedIn && a.windows[0].percentUsed == 40, "Previous account keeps its last reading")
        precondition(snapshot.accounts.first { $0.id == "claude:b" }!.isSignedIn)
        precondition(snapshot.accounts.first { $0.id == "codex:x" }!.isSignedIn, "Other providers are untouched")

        // Signing back in to A replaces its reading and clears the earlier problem.
        snapshot.apply(.failed(account("claude:a", percent: nil, fetched: nil), "expired"), provider: "Claude", at: t)
        var current = snapshot.accounts.first { $0.id == "claude:a" }!
        precondition(current.isSignedIn && current.problem == "expired" && current.windows[0].percentUsed == 40,
                     "A failure for a known account keeps the last good reading")
        precondition(!snapshot.accounts.first { $0.id == "claude:b" }!.isSignedIn)
        snapshot.apply(.reading(account("claude:a", percent: 60)), provider: "Claude", at: t)
        current = snapshot.accounts.first { $0.id == "claude:a" }!
        precondition(current.problem == nil && current.windows[0].percentUsed == 60)

        // A failure with unknown identity changes nothing and is reported instead.
        let before = snapshot.accounts
        precondition(snapshot.apply(.failed(nil, "offline"), provider: "Claude", at: t) == "offline")
        precondition(snapshot.accounts == before)

        snapshot.apply(.signedOut, provider: "Claude", at: t)
        precondition(snapshot.accounts.filter { $0.provider == "Claude" }.allSatisfy { !$0.isSignedIn })
        precondition(snapshot.accounts.count == 3, "Signing out never deletes readings")
        snapshot.forget("claude:b")
        precondition(snapshot.accounts.map(\.id) == ["codex:x", "claude:a"])

        // First sight of an account whose login already expired: shown with the problem, no usage.
        var fresh = WidgetSnapshot.empty
        fresh.apply(.failed(account("claude:c", percent: nil, fetched: nil), "expired"), provider: "Claude", at: t)
        precondition(fresh.accounts.count == 1 && fresh.accounts[0].problem == "expired")

        let reading = account("r", fetched: Date(timeIntervalSince1970: 1_000))
        precondition(!reading.isStale(reading.windows[0], at: Date(timeIntervalSince1970: 1_999)))
        precondition(reading.isStale(reading.windows[0], at: Date(timeIntervalSince1970: 2_000)), "Passed reset invalidates old usage")
        let later = account("r", fetched: Date(timeIntervalSince1970: 2_500))
        precondition(!later.isStale(later.windows[0], at: Date(timeIntervalSince1970: 3_000)), "Readings after the reset are current")

        let now = Date(timeIntervalSince1970: 0)
        precondition(resetText(Date(timeIntervalSince1970: 5_520), now: now) == "in 1h 32m")
        precondition(resetText(Date(timeIntervalSince1970: 20), now: now) == "in 1m")
        precondition(resetText(Date(timeIntervalSince1970: -1), now: now) == "now")
    }

    static func claudeParsingTests() throws {
        let usage = Data("""
        {"five_hour": {"utilization": 13.0, "resets_at": "2026-10-01T20:10:00.154715+00:00"},
         "seven_day": {"utilization": 8.0, "resets_at": "2026-10-07T20:00:00.154752+00:00"},
         "seven_day_opus": null, "extra_usage": {"utilization": null, "resets_at": null},
         "limits": [
          {"kind": "session", "group": "session", "percent": 13, "severity": "normal", "resets_at": "2026-10-01T20:10:00.134939+00:00", "scope": null, "is_active": true},
          {"kind": "weekly_all", "group": "weekly", "percent": 8, "severity": "normal", "resets_at": "2026-10-07T20:00:00.134961+00:00", "scope": null, "is_active": false},
          {"kind": "weekly_scoped", "group": "weekly", "percent": 112, "severity": "normal", "resets_at": "2026-10-07T20:00:00Z", "scope": {"model": {"id": null, "display_name": "Fable"}, "surface": null}, "is_active": false},
          {"kind": "weekly_scoped", "group": "weekly", "percent": 1, "resets_at": null, "scope": {"model": {"display_name": "Fable"}}}
         ]}
        """.utf8)
        let windows = try ClaudeUsage.windows(from: usage)
        precondition(windows.map(\.label) == ["Session", "Weekly", "Weekly · Fable"], "Labels from limits; duplicates dropped")
        precondition(windows.map(\.percentUsed) == [13, 8, 100], "Percentages clamp to 0–100")
        precondition(windows[0].resetsAt == ISO8601DateFormatter().date(from: "2026-10-01T20:10:00Z"), "Microsecond timestamps parse")

        let legacy = try ClaudeUsage.windows(from: Data(#"{"five_hour": {"utilization": 50, "resets_at": null}, "seven_day": {"utilization": 20, "resets_at": "2026-10-07T20:00:00+00:00"}, "seven_day_opus": null}"#.utf8))
        precondition(legacy.map(\.id) == ["five_hour", "seven_day"] && legacy[1].resetsAt != nil)

        let profile = Data(#"{"account": {"uuid": "fb9527b2", "email": "Person@Example.com"}, "organization": {"uuid": "ORG-1", "name": "Org"}}"#.utf8)
        let summary = try ClaudeUsage.account(profile: profile, usage: usage, plan: "max", at: Date(timeIntervalSince1970: 1))
        precondition(summary.id == "claude:person@example.com|org-1" && summary.label == "Person@Example.com" && summary.plan == "Max")
        let ultra = Data(#"{"account": {"email": "p@example.com"}, "organization": {"uuid": "o", "organization_type": "claude_max", "plan_display_name": "Ultra"}}"#.utf8)
        let ultraPlan = try ClaudeUsage.account(profile: ultra, usage: usage, plan: "max", at: .now).plan
        precondition(ultraPlan == "Ultra", "The profile's plan name wins over the credential's subscription type")
        let unsafe = Data(#"{"account": {"email": "p@example.com"}, "organization": {"uuid": "o", "plan_display_name": "<b>Ultra</b>"}}"#.utf8)
        let unsafePlan = try ClaudeUsage.account(profile: unsafe, usage: usage, plan: "max", at: .now).plan
        precondition(unsafePlan == "Max", "A plan name Claude Code would reject falls back to the subscription type")
        precondition(rejected { _ = try ClaudeUsage.account(profile: Data(#"{"account": {}}"#.utf8), usage: usage, plan: nil, at: .now) },
                     "A reading without an account identity is rejected")

        let credential = try ClaudeUsage.credential(from: Data(#"{"claudeAiOauth": {"accessToken": "synthetic", "expiresAt": 1790000000000, "subscriptionType": "max"}}"#.utf8 + [0x0A]))
        precondition(credential.expiresAt == Date(timeIntervalSince1970: 1_790_000_000) && credential.subscriptionType == "max")
        precondition(rejected { _ = try ClaudeUsage.credential(from: Data(#"{"claudeAiOauth": {}}"#.utf8)) })

        let config = Data(#"{"oauthAccount": {"accountUuid": "fb9527b2", "emailAddress": "person@example.com", "organizationUuid": "org-1"}}"#.utf8)
        precondition(ClaudeUsage.signedInAccount(fromConfig: config)?.id == summary.id, "Config and profile identities agree")
        precondition(ClaudeUsage.signedInAccount(fromConfig: Data("{}".utf8)) == nil)
    }

    static func claudeSwapTests() throws {
        let list = Data("""
        {"schemaVersion": 1, "activeAccountNumber": 2, "accounts": [
          {"number": 1, "email": "a@example.com", "organizationUuid": "org-a", "active": false, "usageStatus": "token_expired", "usage": null,
           "lastGoodUsage": {"fiveHour": {"pct": 30.0, "resetsAt": "2026-10-01T20:10:00.029335+00:00"}}, "lastGoodFetchedAt": "2026-10-01T18:00:00Z"},
          {"number": 2, "email": "b@example.com", "organizationUuid": "org-b", "alias": "work", "active": true, "usageStatus": "ok",
           "usage": {"fiveHour": {"pct": 19.0, "resetsAt": "2026-10-01T20:10:00Z", "countdown": "51m"},
                     "sevenDay": {"pct": 8.0, "resetsAt": "2026-10-07T20:00:00Z"},
                     "scoped": [{"pct": 12.0, "resetsAt": "2026-10-07T20:00:00Z", "name": "Fable"}]},
           "usageFetchedAt": "2026-10-01T19:18:04Z", "usageAgeSeconds": 0.0},
          {"number": 3, "email": "c@example.com", "organizationUuid": "", "active": false, "usageStatus": "relogin_required", "usage": null}
        ]}
        """.utf8)
        guard case .readings(let rows) = try ClaudeSwapUsage.outcome(list: list) else { preconditionFailure("Expected readings") }
        precondition(rows.map(\.id) == ["claude:a@example.com|org-a", "claude:b@example.com|org-b", "claude:c@example.com"])
        precondition(rows.map(\.isSignedIn) == [false, true, false] && rows[1].label == "work")
        precondition(rows[1].windows.map(\.id) == ["session", "weekly_all", "weekly_scoped:Fable"], "Window IDs match the direct read")
        precondition(rows[1].windows.map(\.percentUsed) == [19, 8, 12] && rows[1].problem == nil)
        precondition(rows[0].windows.first?.percentUsed == 30 && rows[0].problem != nil && rows[0].lastSuccessfulFetch != nil,
                     "Last-good usage is shown alongside the problem")
        precondition(rows[2].windows.isEmpty && rows[2].problem?.contains("--slot 3") == true)
        precondition(rejected { _ = try ClaudeSwapUsage.outcome(list: Data(#"{"schemaVersion": 1, "error": {"message": "x"}}"#.utf8)) } == false)
        precondition(rejected { _ = try ClaudeSwapUsage.outcome(list: Data(#"{"error": {"message": "locked"}}"#.utf8)) })

        // A fresher direct read of the signed-in account replaces its cached claude-swap reading.
        let fetched = rows[1].lastSuccessfulFetch!
        let opened = UsageWindow(id: "session", label: "Session", percentUsed: 0, resetsAt: fetched.addingTimeInterval(18_000))
        var signedIn = AccountSummary(id: rows[1].id, label: "b@example.com", provider: "Claude", plan: "Max", windows: [opened],
                                      lastSuccessfulFetch: fetched.addingTimeInterval(120), isSignedIn: true)
        let overlaid = ClaudeSwapUsage.overlay(rows, with: signedIn)
        precondition(overlaid[1].windows == [opened] && overlaid[1].label == "work" && overlaid[1].plan == "Max")
        precondition(overlaid[0] == rows[0] && overlaid[2] == rows[2], "Other accounts are untouched")
        signedIn.lastSuccessfulFetch = fetched.addingTimeInterval(-60)
        precondition(ClaudeSwapUsage.overlay(rows, with: signedIn) == rows, "An older direct read doesn't win")
        precondition(UsageWindow(id: "s", label: "S", percentUsed: 0, resetsAt: nil).isIdle && !opened.isIdle)

        let slots = try ["claude:b@example.com|org-b", "claude:c@example.com", "claude:b@example.com|other-org"]
            .map { try ClaudeSwapUsage.slot(for: $0, list: list) }
        precondition(slots == [2, 3, nil], "Slots resolve by email + organization; no-org accounts too; another org is a different account")
        try ClaudeSwapUsage.checkSwitch(Data(#"{"schemaVersion": 1, "switched": true, "reason": "switched", "message": "Switched"}"#.utf8))
        try ClaudeSwapUsage.checkSwitch(Data(#"{"schemaVersion": 1, "switched": false, "reason": "already-active"}"#.utf8))
        do {
            try ClaudeSwapUsage.checkSwitch(Data(#"{"schemaVersion": 1, "switched": false, "reason": "session-running", "message": "Exit the session first"}"#.utf8))
            preconditionFailure("A refused switch must throw")
        } catch { precondition(error.localizedDescription == "Exit the session first", "claude-swap's reason is shown") }
        precondition(rejected { try ClaudeSwapUsage.checkSwitch(Data(#"{"schemaVersion": 1, "error": {"type": "X", "message": "locked"}}"#.utf8)) })

        // Merging: a slot with no usage keeps the card's previous reading and plan; the active flag follows claude-swap.
        var snapshot = WidgetSnapshot.empty
        var direct = rows[2]
        direct.windows = [.init(id: "session", label: "Session", percentUsed: 55, resetsAt: nil)]
        direct.problem = nil
        direct.plan = "Max"
        direct.isSignedIn = true
        snapshot.apply(.reading(direct), provider: "Claude", at: .now)
        snapshot.apply(.readings(rows), provider: "Claude", at: .now)
        let c = snapshot.accounts.first { $0.id == "claude:c@example.com" }!
        precondition(c.windows.first?.percentUsed == 55 && c.plan == "Max" && !c.isSignedIn && c.problem != nil)
        precondition(snapshot.accounts.filter(\.isSignedIn).map(\.id) == ["claude:b@example.com|org-b"])

        // New accounts join their provider's group; legacy UUID-keyed Claude cards are dropped.
        var grouped = WidgetSnapshot.empty
        grouped.apply(.reading(account("claude:fb9527b2-0000")), provider: "Claude", at: .now)
        grouped.apply(.reading(account("codex:x", provider: "Codex")), provider: "Codex", at: .now)
        grouped.apply(.readings(rows), provider: "Claude", at: .now)
        precondition(grouped.accounts.map(\.provider) == ["Claude", "Claude", "Claude", "Claude", "Codex"])
        grouped.removeLegacyAccounts()
        precondition(grouped.accounts.map(\.id) == rows.map(\.id) + ["codex:x"])
    }

    static func alertTests() {
        let now = Date(timeIntervalSince1970: 10_000)
        func claude(_ id: String, fable: Double, session: Double = 10, fetched: TimeInterval = 9_000) -> AccountSummary {
            AccountSummary(id: id, label: id, provider: "Claude", plan: nil,
                           windows: [.init(id: "session", label: "Session", percentUsed: session, resetsAt: now.addingTimeInterval(3_600)),
                                     .init(id: "weekly_scoped:Fable", label: "Weekly · Fable", percentUsed: fable, resetsAt: now.addingTimeInterval(5_520))],
                           lastSuccessfulFetch: Date(timeIntervalSince1970: fetched), isSignedIn: id == "work")
        }
        var snapshot = WidgetSnapshot(generatedAt: now, accounts: [claude("work", fable: 94), claude("personal", fable: 12),
                                                                     claude("spare", fable: 40)])
        var (alerts, alerted) = LimitAlerts.evaluate(snapshot, threshold: 90, alerted: [], now: now)
        precondition(alerts.map(\.key) == ["work#weekly_scoped:Fable"], "Only windows at or over the threshold alert")
        precondition(alerts[0].title == "Weekly · Fable limit: 94% used")
        precondition(alerts[0].body == "work · Claude · resets in 1h 32m. personal is at 12%.", "Names the account with the most room on that limit")

        // No repeat while still over; nothing for a wobble above the re-arm margin.
        snapshot.accounts[0].windows[1] = .init(id: "weekly_scoped:Fable", label: "Weekly · Fable", percentUsed: 87, resetsAt: now.addingTimeInterval(5_520))
        (alerts, alerted) = LimitAlerts.evaluate(snapshot, threshold: 90, alerted: alerted, now: now)
        snapshot.accounts[0].windows[1] = .init(id: "weekly_scoped:Fable", label: "Weekly · Fable", percentUsed: 96, resetsAt: now.addingTimeInterval(5_520))
        (alerts, alerted) = LimitAlerts.evaluate(snapshot, threshold: 90, alerted: alerted, now: now)
        precondition(alerts.isEmpty, "One alert per window until it resets")

        // After the reset usage drops, which re-arms the window for the next period.
        snapshot.accounts[0].windows[1] = .init(id: "weekly_scoped:Fable", label: "Weekly · Fable", percentUsed: 2, resetsAt: now.addingTimeInterval(600_000))
        (alerts, alerted) = LimitAlerts.evaluate(snapshot, threshold: 90, alerted: alerted, now: now)
        precondition(alerts.isEmpty && alerted.isEmpty)
        snapshot.accounts[0].windows[1] = .init(id: "weekly_scoped:Fable", label: "Weekly · Fable", percentUsed: 91, resetsAt: now.addingTimeInterval(600_000))
        (alerts, _) = LimitAlerts.evaluate(snapshot, threshold: 90, alerted: alerted, now: now)
        precondition(alerts.count == 1)

        // Readings from before a passed reset, demo data, and no alternative with room.
        let stale = WidgetSnapshot(generatedAt: now, accounts: [claude("work", fable: 99, fetched: 1_000)])
        precondition(LimitAlerts.evaluate(stale, threshold: 90, alerted: [], now: now.addingTimeInterval(6_000)).alerts.isEmpty,
                     "Usage from before a reset doesn't alert")
        precondition(LimitAlerts.evaluate(.demo(), threshold: 50, alerted: [], now: now).alerts.isEmpty)
        let alone = WidgetSnapshot(generatedAt: now, accounts: [claude("work", fable: 95, session: 92), claude("personal", fable: 93)])
        let both = LimitAlerts.evaluate(alone, threshold: 90, alerted: [], now: now).alerts
        precondition(both.count == 3 && !both[1].body.contains(" is at "), "Session and Fable alert separately; no suggestion when nobody has room")
    }

    static func codexParsingTests() throws {
        let account = Data(#"{"account": {"type": "chatgpt", "email": "person@example.com", "planType": "prolite"}, "requiresOpenaiAuth": true}"#.utf8)
        let limits = Data("""
        {"accountId": "acct-1", "ordinaryUsageAllowed": true,
         "rateLimits": {"limitId": "codex", "planType": "prolite", "primary": {"usedPercent": 70, "windowDurationMins": 10080, "resetsAt": 1790000000}, "secondary": null},
         "rateLimitsByLimitId": {
          "other": {"limitId": "other", "limitName": "Spark", "primary": {"usedPercent": 5, "windowDurationMins": 300, "resetsAt": null}},
          "codex": {"limitId": "codex", "planType": "prolite", "primary": {"usedPercent": 70, "windowDurationMins": 10080, "resetsAt": 1790000000}, "secondary": {"usedPercent": 12, "windowDurationMins": 120}}
         }}
        """.utf8)
        guard case .reading(let summary) = try CodexUsage.outcome(account: account, rateLimits: limits, at: Date(timeIntervalSince1970: 1)) else {
            preconditionFailure("Expected a reading")
        }
        precondition(summary.id == "codex:acct-1" && summary.plan == "Pro Lite" && summary.label == "person@example.com")
        precondition(summary.windows.map(\.label) == ["Weekly", "2h", "Spark · Session"], "Codex bucket first, compatibility view not double-counted")
        precondition(summary.windows[0].percentUsed == 70 && summary.windows[0].resetsAt == Date(timeIntervalSince1970: 1_790_000_000))

        let single = Data(#"{"accountId": null, "rateLimits": {"primary": {"usedPercent": 3, "windowDurationMins": 300}}}"#.utf8)
        guard case .reading(let fallback) = try CodexUsage.outcome(account: account, rateLimits: single, at: .now) else {
            preconditionFailure("Expected a reading")
        }
        precondition(fallback.id == "codex:person@example.com" && fallback.windows.map(\.label) == ["Session"])

        let signedOut = try CodexUsage.outcome(account: Data(#"{"account": null, "requiresOpenaiAuth": true}"#.utf8), rateLimits: nil, at: .now)
        precondition(signedOut == .signedOut)
        guard case .failed(nil, _) = try CodexUsage.outcome(account: Data(#"{"account": {"type": "apiKey"}}"#.utf8), rateLimits: nil, at: .now) else {
            preconditionFailure("API-key sign-in has no plan limits")
        }
    }
}
