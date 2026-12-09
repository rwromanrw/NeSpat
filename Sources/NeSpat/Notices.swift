import Foundation
@preconcurrency import UserNotifications

// MARK: - Локальные уведомления (без сети)

enum Notices {
    private static let warnId = "local.nespat.timer.warn"

    static func requestAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    /// За 5 минут до конца таймера.
    static func timerFiveMinutesLeft() {
        let content = UNMutableNotificationContent()
        content.title = "Не спать"
        content.body = "Осталось меньше 5 минут. Открой панель и нажми «Еще +1 ч», если нужно продлить."
        content.sound = .default
        let request = UNNotificationRequest(identifier: warnId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
