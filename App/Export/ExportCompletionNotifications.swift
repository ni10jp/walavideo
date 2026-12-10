import UserNotifications
import WalavideoCore

/// 完了通知の表示はmacOSの通知許可と利用者の設定に従う。
final class ExportCompletionNotifications: NSObject, UNUserNotificationCenterDelegate, Sendable {
    private static let delegate = ExportCompletionNotifications()

    /// Asks once, when a person starts an export; the system remembers the answer.
    static func requestAuthorizationIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        do {
            _ = try await center.requestAuthorization(options: [.alert])
        } catch {
            // Without permission the completion notice is simply not shown.
        }
    }

    static func post() async {
        let content = UNMutableNotificationContent()
        content.title = WStrings.exportCompleted
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        do {
            try await center.add(request)
        } catch {
            // 保存済みの動画を、通知の失敗によって書き出し失敗と扱わない。
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
