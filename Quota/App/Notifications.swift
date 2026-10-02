import Foundation
import OSLog
import UserNotifications

private let log = Logger(subsystem: "com.luca.Quota", category: "alerts")

/// Posts a notification when a usage window reaches the alert threshold.
@MainActor final class LimitNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let enabledKey = "limitAlertsEnabled"
    static let thresholdKey = "limitAlertThreshold"
    private static let alertedKey = "limitAlertsSent"

    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
    }

    func evaluate(_ snapshot: WidgetSnapshot) {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.enabledKey) as? Bool ?? true else { return }
        Task {
            // Without permission, leave alerts pending so they're delivered once it's granted.
            guard await authorize() else { return }
            let threshold = defaults.object(forKey: Self.thresholdKey) as? Double ?? LimitAlerts.defaultThreshold
            let previous = Set(defaults.stringArray(forKey: Self.alertedKey) ?? [])
            let (alerts, alerted) = LimitAlerts.evaluate(snapshot, threshold: threshold, alerted: previous, now: .now)
            // Persisted so relaunching doesn't repeat alerts for the same window.
            defaults.set(Array(alerted).sorted(), forKey: Self.alertedKey)
            for alert in alerts { await post(id: alert.key, title: alert.title, body: alert.body) }
        }
    }

    /// Returns false when notifications are off for Quota.
    func sendTest() async -> Bool {
        guard await authorize() else { return false }
        await post(id: "test", title: "Quota alerts are on",
                   body: "You'll be notified when a session, weekly, or per-model limit reaches its threshold.")
        return true
    }

    func isDenied() async -> Bool {
        await center.notificationSettings().authorizationStatus == .denied
    }

    /// Asks on first use, so the prompt appears when there's something to show.
    private func authorize() async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: return true
        // Only System Settings can undo a denial; asking again would fail every refresh.
        case .denied: return false
        default: log.notice("Requesting notification permission")
        }
        do {
            if try await center.requestAuthorization(options: [.alert, .sound]) { return true }
            log.error("Notifications are turned off for Quota")
        } catch {
            log.error("Notification permission failed: \(error.localizedDescription, privacy: .public)")
        }
        return false
    }

    private func post(id: String, title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        do {
            // Same identifier replaces an earlier notification for the window.
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            log.notice("Posted alert")
        } catch {
            log.error("Posting alert failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Menu-bar apps are often frontmost while the panel is open; show banners anyway.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
