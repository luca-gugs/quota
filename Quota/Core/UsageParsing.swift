import Foundation

enum ParseError: Error { case malformed(String) }

enum SwitchError: LocalizedError {
    case refused(String)

    var errorDescription: String? {
        switch self { case .refused(let reason): reason }
    }
}

private typealias JSON = [String: Any]

private func object(_ data: Data) throws -> JSON {
    guard let value = try JSONSerialization.jsonObject(with: data) as? JSON else { throw ParseError.malformed("not an object") }
    return value
}

private func percent(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, number.doubleValue.isFinite else { return nil }
    return min(max(number.doubleValue, 0), 100)
}

/// Accepts the fractional-second precision Anthropic returns (microseconds), which
/// ISO8601DateFormatter rejects.
func parseTimestamp(_ value: Any?) -> Date? {
    guard let text = value as? String else { return nil }
    let formatter = ISO8601DateFormatter()
    let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return formatter.date(from: trimmed)
}

private func uniqued(_ windows: [UsageWindow]) -> [UsageWindow] {
    var seen = Set<String>()
    return windows.filter { seen.insert($0.id).inserted }
}

// MARK: - Claude (Claude Code login, /api/oauth/usage and /api/oauth/profile)

enum ClaudeUsage {
    static let provider = "Claude"

    struct Credential {
        let accessToken: String
        let expiresAt: Date?
        let subscriptionType: String?
    }

    /// The JSON Claude Code stores in its "Claude Code-credentials" Keychain item.
    static func credential(from data: Data) throws -> Credential {
        guard let oauth = try object(data)["claudeAiOauth"] as? JSON,
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { throw ParseError.malformed("credential") }
        let expiry = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return Credential(accessToken: token, expiresAt: expiry, subscriptionType: oauth["subscriptionType"] as? String)
    }

    /// Email plus organization is the identity both Claude Code and claude-swap expose.
    static func accountID(email: String, organization: String?) -> String {
        "claude:" + [email.lowercased(), organization?.lowercased()].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "|")
    }

    /// Identity of the signed-in account from ~/.claude.json, used to attribute failures
    /// when the token cannot be used. Contains no secrets.
    static func signedInAccount(fromConfig data: Data) -> AccountSummary? {
        guard let account = (try? object(data))?["oauthAccount"] as? JSON,
              let email = account["emailAddress"] as? String, !email.isEmpty else { return nil }
        return AccountSummary(id: accountID(email: email, organization: account["organizationUuid"] as? String), label: email,
                              provider: provider, plan: nil, windows: [], lastSuccessfulFetch: nil, isSignedIn: true)
    }

    static func account(profile: Data, usage: Data, plan: String?, at date: Date) throws -> AccountSummary {
        let root = try object(profile)
        guard let account = root["account"] as? JSON,
              let email = account["email"] as? String, !email.isEmpty
        else { throw ParseError.malformed("profile") }
        let organization = root["organization"] as? JSON
        return AccountSummary(id: accountID(email: email, organization: organization?["uuid"] as? String), label: email,
                              provider: provider, plan: planDisplayName(organization) ?? plan.map(\.capitalized),
                              windows: try windows(from: usage), lastSuccessfulFetch: date, isSignedIn: true)
    }

    /// The plan's marketing name (e.g. "Ultra", whose credential still says subscriptionType "max").
    /// Same validation Claude Code applies before showing it.
    private static func planDisplayName(_ organization: JSON?) -> String? {
        guard let name = organization?["plan_display_name"] as? String,
              name.range(of: #"^[\p{L}\p{N}](?:[\p{L}\p{N} .+-]{0,38}[\p{L}\p{N}+])?$"#, options: .regularExpression) != nil
        else { return nil }
        return name
    }

    static func windows(from usage: Data) throws -> [UsageWindow] {
        let root = try object(usage)
        if let limits = root["limits"] as? [JSON], !limits.isEmpty {
            return uniqued(limits.compactMap { limit in
                guard let kind = limit["kind"] as? String else { return nil }
                let scope = scopeName(limit["scope"])
                return UsageWindow(id: [kind, scope].compactMap { $0 }.joined(separator: ":"),
                                   label: [label(forKind: kind), scope].compactMap { $0 }.joined(separator: " · "),
                                   percentUsed: percent(limit["percent"]), resetsAt: parseTimestamp(limit["resets_at"]))
            })
        }
        // Older response shape.
        let legacy = [("five_hour", "Session"), ("seven_day", "Weekly"),
                      ("seven_day_opus", "Weekly · Opus"), ("seven_day_sonnet", "Weekly · Sonnet")]
        return legacy.compactMap { key, label in
            guard let window = root[key] as? JSON, let used = percent(window["utilization"]) else { return nil }
            return UsageWindow(id: key, label: label, percentUsed: used, resetsAt: parseTimestamp(window["resets_at"]))
        }
    }

    private static func label(forKind kind: String) -> String {
        switch kind {
        case "session": "Session"
        case "weekly_all", "weekly_scoped": "Weekly"
        default: kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private static func scopeName(_ scope: Any?) -> String? {
        guard let scope = scope as? JSON else { return nil }
        for key in ["model", "surface"] {
            if let named = scope[key] as? JSON, let name = named["display_name"] as? String, !name.isEmpty { return name }
            if let name = scope[key] as? String, !name.isEmpty { return name }
        }
        return nil
    }
}

// MARK: - claude-swap (`cswap list --json`, schema v1)

enum ClaudeSwapUsage {
    static func outcome(list data: Data) throws -> RefreshOutcome {
        let root = try object(data)
        guard root["schemaVersion"] as? Int == 1 else {
            let message = ((root["error"] as? JSON)?["message"] as? String) ?? "unsupported claude-swap output"
            throw ParseError.malformed(message)
        }
        let rows = root["accounts"] as? [JSON] ?? []
        return .readings(rows.compactMap { row in
            guard let email = row["email"] as? String, !email.isEmpty else { return nil }
            let status = row["usageStatus"] as? String ?? "unavailable"
            // Rows that can't be read now may still carry a display-grade last reading.
            let usage = (row["usage"] as? JSON) ?? (row["lastGoodUsage"] as? JSON)
            let fetched = parseTimestamp(row["usageFetchedAt"] ?? row["lastGoodFetchedAt"])
            let alias = (row["alias"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return AccountSummary(id: ClaudeUsage.accountID(email: email, organization: row["organizationUuid"] as? String),
                                  label: alias ?? email, provider: ClaudeUsage.provider, plan: nil,
                                  windows: usage.map(windows) ?? [], lastSuccessfulFetch: usage == nil ? nil : fetched,
                                  isSignedIn: row["active"] as? Bool ?? false,
                                  problem: status == "ok" ? nil : problem(status, slot: row["number"] as? Int))
        })
    }

    /// The slot claude-swap currently uses for an account. Slots can be moved, so resolve
    /// this right before switching rather than remembering it.
    static func slot(for id: String, list data: Data) throws -> Int? {
        let rows = try object(data)["accounts"] as? [JSON] ?? []
        let row = rows.first { row in
            (row["email"] as? String).map { ClaudeUsage.accountID(email: $0, organization: row["organizationUuid"] as? String) } == id
        }
        return row?["number"] as? Int
    }

    /// claude-swap caches each reading for minutes, so a session window that opened since its
    /// last poll would still show as idle. The direct read of the signed-in account is fresher;
    /// it replaces that account's row when it's newer. Other accounts are left as listed.
    static func overlay(_ accounts: [AccountSummary], with direct: AccountSummary) -> [AccountSummary] {
        accounts.map { row in
            guard row.id == direct.id,
                  (direct.lastSuccessfulFetch ?? .distantPast) > (row.lastSuccessfulFetch ?? .distantPast) else { return row }
            var merged = row
            merged.windows = direct.windows
            merged.lastSuccessfulFetch = direct.lastSuccessfulFetch
            merged.plan = direct.plan ?? row.plan
            merged.problem = nil
            return merged
        }
    }

    /// Interprets `cswap switch --json`; throws with claude-swap's reason when it didn't switch.
    static func checkSwitch(_ data: Data) throws {
        let root = try object(data)
        if let error = root["error"] as? JSON {
            throw SwitchError.refused(error["message"] as? String ?? "claude-swap reported an error.")
        }
        guard root["switched"] as? Bool == true || root["reason"] as? String == "already-active" else {
            throw SwitchError.refused(root["message"] as? String ?? root["reason"] as? String ?? "claude-swap didn't switch.")
        }
    }

    /// Same window IDs as the direct Claude read, so cards don't change when the source does.
    private static func windows(_ usage: JSON) -> [UsageWindow] {
        func window(_ id: String, _ label: String, _ entry: Any?) -> UsageWindow? {
            guard let entry = entry as? JSON, let used = percent(entry["pct"]) else { return nil }
            return UsageWindow(id: id, label: label, percentUsed: used, resetsAt: parseTimestamp(entry["resetsAt"]))
        }
        let scoped = (usage["scoped"] as? [JSON] ?? []).compactMap { entry -> UsageWindow? in
            guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
            return window("weekly_scoped:\(name)", "Weekly · \(name)", entry)
        }
        return uniqued([window("session", "Session", usage["fiveHour"]), window("weekly_all", "Weekly", usage["sevenDay"])]
            .compactMap { $0 } + scoped)
    }

    private static func problem(_ status: String, slot: Int?) -> String {
        let slotText = slot.map { " \($0)" } ?? ""
        switch status {
        case "token_expired": return "Login expired; it refreshes the next time this account is used."
        case "relogin_required": return "Needs a fresh login: /login in Claude Code, then `cswap add --slot\(slotText)`."
        case "keychain_unavailable": return "Couldn't read this account's login from Keychain."
        case "foreign_credential": return "Claude Code is signed in to a different account than claude-swap expects."
        case "api_key": return "Uses an API key, which has no plan limits."
        default: return "Usage unavailable right now."
        }
    }
}

// MARK: - Codex (codex app-server account/read and account/rateLimits/read)

enum CodexUsage {
    static let provider = "Codex"

    static func outcome(account accountResult: Data, rateLimits: Data?, at date: Date) throws -> RefreshOutcome {
        guard let account = try object(accountResult)["account"] as? JSON else { return .signedOut }
        guard account["type"] as? String == "chatgpt" else {
            return .failed(nil, "Codex is signed in with an API key, which has no plan limits.")
        }
        let email = account["email"] as? String
        guard let rateLimits else { throw ParseError.malformed("rate limits") }
        let root = try object(rateLimits)
        let accountID = (root["accountId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? email ?? "default"
        var buckets = (root["rateLimitsByLimitId"] as? [String: JSON]).map { Array($0.values) } ?? []
        if buckets.isEmpty, let single = root["rateLimits"] as? JSON { buckets = [single] }
        buckets.sort { (bucketID($0) == "codex" ? 0 : 1, bucketID($0)) < (bucketID($1) == "codex" ? 0 : 1, bucketID($1)) }
        let windows = buckets.flatMap { bucket -> [UsageWindow] in
            let id = bucketID(bucket)
            let prefix = id == "codex" ? nil : (bucket["limitName"] as? String ?? id)
            return ["primary", "secondary"].compactMap { slot in
                guard let window = bucket[slot] as? JSON, let used = percent(window["usedPercent"]) else { return nil }
                let reset = (window["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                let name = durationLabel(window["windowDurationMins"] as? NSNumber) ?? slot.capitalized
                return UsageWindow(id: "\(id):\(slot)", label: [prefix, name].compactMap { $0 }.joined(separator: " · "),
                                   percentUsed: used, resetsAt: reset)
            }
        }
        let plan = (account["planType"] as? String).map(planLabel)
        return .reading(AccountSummary(id: "codex:\(accountID)", label: email ?? "Codex account", provider: provider,
                                       plan: plan, windows: uniqued(windows), lastSuccessfulFetch: date, isSignedIn: true))
    }

    private static func bucketID(_ bucket: JSON) -> String { bucket["limitId"] as? String ?? "codex" }

    private static func durationLabel(_ minutes: NSNumber?) -> String? {
        guard let minutes = minutes?.intValue, minutes > 0 else { return nil }
        switch minutes {
        case 300: return "Session"
        case 10_080: return "Weekly"
        case ..<1_440: return "\(minutes / 60)h"
        default: return "\(minutes / 1_440)d"
        }
    }

    private static func planLabel(_ plan: String) -> String {
        switch plan {
        case "prolite": "Pro Lite"
        case "promax": "Pro Max"
        default: plan.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
