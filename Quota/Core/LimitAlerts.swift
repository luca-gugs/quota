import Foundation

/// A usage window that crossed the alert threshold.
struct LimitAlert: Equatable {
    let key: String
    let title: String
    let body: String
}

enum LimitAlerts {
    static let defaultThreshold = 90.0
    /// Re-arm only once usage falls this far below the threshold (normally at a reset),
    /// so readings that wobble around the line don't alert twice.
    static let rearmMargin = 5.0

    /// Alerts once per account window when it reaches the threshold, then again after it
    /// resets. Returns the new alerts and the updated set of windows already alerted for.
    static func evaluate(_ snapshot: WidgetSnapshot, threshold: Double, alerted: Set<String>,
                         now: Date) -> (alerts: [LimitAlert], alerted: Set<String>) {
        guard !snapshot.isDemo else { return ([], alerted) }
        var alerted = alerted
        var alerts: [LimitAlert] = []
        for account in snapshot.accounts {
            for window in account.windows {
                guard let used = window.percentUsed, !account.isStale(window, at: now) else { continue }
                let key = "\(account.id)#\(window.id)"
                if used < threshold - rearmMargin {
                    alerted.remove(key)
                    continue
                }
                guard used >= threshold, alerted.insert(key).inserted else { continue }
                var body = "\(account.label) · \(account.provider)"
                if let reset = window.resetsAt { body += " · resets \(resetText(reset, now: now))" }
                if let other = roomiest(for: window, besides: account, in: snapshot, below: threshold, now: now) {
                    body += ". \(other.account.label) is at \(Int(other.used.rounded()))%."
                }
                alerts.append(LimitAlert(key: key, title: "\(window.label) limit: \(Int(used.rounded()))% used", body: body))
            }
        }
        return (alerts, alerted)
    }

    /// The same provider's account with the most room left on the same window, if any is under the threshold.
    private static func roomiest(for window: UsageWindow, besides account: AccountSummary, in snapshot: WidgetSnapshot,
                                 below threshold: Double, now: Date) -> (account: AccountSummary, used: Double)? {
        snapshot.accounts
            .filter { $0.provider == account.provider && $0.id != account.id }
            .compactMap { other -> (account: AccountSummary, used: Double)? in
                guard let match = other.windows.first(where: { $0.id == window.id }), !other.isStale(match, at: now),
                      let used = match.percentUsed, used < threshold else { return nil }
                return (other, used)
            }
            .min { $0.used < $1.used }
    }
}
