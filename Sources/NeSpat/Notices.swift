import Foundation
@preconcurrency import UserNotifications

// MARK: - Локальные уведомления (без сети)

enum Notices {
    private static let warnId = "local.nespat.timer.warn"
    private static let batteryId = "local.nespat.battery.warn"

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

    /// Заряд ниже 20% при включенном режиме (экран открыт).
    static func lowBattery(percent: Int) {
        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = "Не спать"
        content.body = "Заряд \(percent)%, не на зарядке. Ниже 10% режим попробует выключиться сам (нужны права или кэш пароля)."
        content.sound = .default
        let request = UNNotificationRequest(identifier: batteryId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
