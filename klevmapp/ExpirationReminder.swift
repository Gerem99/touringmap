import Foundation
import UserNotifications

/// Reminds you a day before this Xcode-installed build stops launching.
/// Profiles from a free developer account last only 7 days.
class ExpirationReminder {
    static let shared = ExpirationReminder()

    /// How long before expiry the reminder fires.
    private let reminderLead: TimeInterval = 86400
    /// Notification permission is only requested once the reminder is this
    /// close, so launching right after an install is not interrupted by a
    /// system prompt over the map.
    private let askWindow: TimeInterval = 3 * 86400

    func setupReminder() {
        // Checked before anything else: builds without a profile (simulator,
        // App Store) never expire, so there is nothing to ask permission for.
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let expirationDate = Self.expirationDate(fromProfileAt: path) else {
            return
        }

        let reminderDate = expirationDate.addingTimeInterval(-reminderLead)
        guard reminderDate > Date() else { return }

        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                self.scheduleExpirationNotification(at: reminderDate)
            case .notDetermined:
                guard reminderDate.timeIntervalSinceNow < self.askWindow else { return }
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted {
                        self.scheduleExpirationNotification(at: reminderDate)
                    }
                }
            default:
                break  // Denied: respect it and don't ask again.
            }
        }
    }

    /// Reads `ExpirationDate` from a provisioning profile.
    static func expirationDate(fromProfileAt path: String) -> Date? {
        // The profile is a signed binary (CMS) wrapping an XML plist. Decoding
        // it as ASCII fails on the first byte above 127, so the reminder was
        // never scheduled. Latin-1 maps every byte, and the XML inside is
        // plain ASCII either way.
        guard let provisionString = try? String(contentsOfFile: path, encoding: .isoLatin1) else {
            return nil
        }

        // Look for <key>ExpirationDate</key>\n<date>...</date>
        guard let keyRange = provisionString.range(of: "<key>ExpirationDate</key>") else { return nil }

        let searchRange = keyRange.upperBound..<provisionString.endIndex
        guard let dateStartRange = provisionString.range(of: "<date>", range: searchRange),
              let dateEndRange = provisionString.range(of: "</date>", range: dateStartRange.upperBound..<provisionString.endIndex) else {
            return nil
        }

        let dateString = String(provisionString[dateStartRange.upperBound..<dateEndRange.lowerBound])
        return ISO8601DateFormatter().date(from: dateString)
    }

    private func scheduleExpirationNotification(at reminderDate: Date) {
        let content = UNMutableNotificationContent()
        content.title = "App Expiration Reminder"
        content.body = "klevmapp will expire in 24 hours. Please reconnect to your Mac to refresh the signing certificate."
        content.sound = .default

        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: reminderDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)

        // A fixed identifier, so a reinstall with a fresh profile replaces the
        // old reminder instead of adding a second one.
        let request = UNNotificationRequest(identifier: "expirationReminder", content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Error scheduling expiration notification: \(error)")
            } else {
                print("Expiration notification scheduled for \(reminderDate)")
            }
        }
    }
}
