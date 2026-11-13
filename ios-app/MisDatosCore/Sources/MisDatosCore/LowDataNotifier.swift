import Foundation
import UserNotifications

/// Notificación "Te quedan pocos datos": una sola vez por ciclo y por línea.
/// Se recuerda la fecha de corte con la que ya se avisó; al empezar un ciclo nuevo se vuelve a armar.
public enum LowDataNotifier {
    public static func check(_ account: Account, _ entry: UsageEntry, defaults: UserDefaults = AppGroup.defaults) {
        guard !entry.isCached, LowData.isLow(entry) else { return }
        let cycle = entry.cutoffDate.isEmpty ? "sin-fecha" : entry.cutoffDate
        let key = "lowdata_\(account.id)"
        guard defaults.string(forKey: key) != cycle else { return } // ya avisamos en este ciclo

        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "\(account.alias): te quedan \(entry.remainingText)"
            content.body = "\(entry.daysLeftText) para el corte · \(entry.dailyAllowanceText) para que te alcance"
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "lowdata-\(account.id)", content: content, trigger: nil))
            defaults.set(cycle, forKey: key)
        }
    }

    public static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }
}
