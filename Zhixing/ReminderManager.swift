import Foundation
import UserNotifications

final class ReminderManager {
    static let shared = ReminderManager()
    private let center = UNUserNotificationCenter.current()
    private let localPrefix = "zhixing_local_"
    private let eveningPrefix = "zhixing_evening_"

    private var cachedNotificationGranted = false

    init() {
        refreshPermissionCache()
    }

    func refreshPermissionCache() {
        center.getNotificationSettings { [weak self] settings in
            self?.cachedNotificationGranted = (
                settings.authorizationStatus == .authorized ||
                settings.authorizationStatus == .provisional ||
                settings.authorizationStatus == .ephemeral
            )
        }
    }

    func statusJSONString() -> String {
        refreshPermissionCache()
        let dict: [String: Any] = [
            "notificationGranted": cachedNotificationGranted,
            "exactAlarmGranted": true,
            "fullScreenIntentGranted": true,
            "needsNotificationPermission": true,
            "needsExactAlarmPermission": false,
            "needsFullScreenIntentPermission": false,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let raw = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return raw
    }

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            self?.cachedNotificationGranted = granted
        }
    }

    func clearAll() {
        center.removeAllPendingNotificationRequests()
    }

    func syncLocalReminders(itemsJSON: String) {
        guard let data = itemsJSON.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return }

        center.getPendingNotificationRequests { [weak self] pending in
            guard let self else { return }
            let toRemove = pending.map(\.identifier).filter { $0.hasPrefix(self.localPrefix) }
            if !toRemove.isEmpty {
                self.center.removePendingNotificationRequests(withIdentifiers: toRemove)
            }
            for item in items {
                let id = (item["id"] as? String) ?? UUID().uuidString
                let title = (item["title"] as? String) ?? "知行提醒"
                let body = (item["body"] as? String) ?? "该完成计划啦"
                let pattern = (item["pattern"] as? String) ?? "daily"
                let days = (item["days"] as? [Int]) ?? []
                let times = (item["times"] as? [String]) ?? []

                for (tIdx, timeStr) in times.enumerated() {
                    let parts = timeStr.split(separator: ":").compactMap { Int($0) }
                    guard parts.count >= 2 else { continue }
                    let hour = parts[0]
                    let minute = parts[1]

                    if pattern == "weekly" && !days.isEmpty {
                        for day in days {
                            // 前端约定 1=周一..7=周日；iOS weekday 1=周日..7=周六
                            let iosWeekday = (day % 7) + 1
                            var comps = DateComponents()
                            comps.weekday = iosWeekday
                            comps.hour = hour
                            comps.minute = minute
                            self.schedule(
                                id: "\(self.localPrefix)\(id)_w\(day)_\(tIdx)",
                                title: title,
                                body: body,
                                components: comps
                            )
                        }
                    } else {
                        var comps = DateComponents()
                        comps.hour = hour
                        comps.minute = minute
                        self.schedule(
                            id: "\(self.localPrefix)\(id)_d_\(tIdx)",
                            title: title,
                            body: body,
                            components: comps
                        )
                    }
                }
            }
        }
    }

    func syncEveningReminder(enabled: Bool, remindFrom: String, remindUntil: String, intervalMinutes: Int) {
        center.getPendingNotificationRequests { [weak self] pending in
            guard let self else { return }
            let toRemove = pending.map(\.identifier).filter { $0.hasPrefix(self.eveningPrefix) }
            if !toRemove.isEmpty {
                self.center.removePendingNotificationRequests(withIdentifiers: toRemove)
            }
            guard enabled, intervalMinutes > 0 else { return }
            let start = self.parseMinutes(remindFrom) ?? (20 * 60)
            let end = self.parseMinutes(remindUntil) ?? (22 * 60)
            let step = max(5, min(60, intervalMinutes))
            var cur = start
            var idx = 0
            while cur <= end && idx < 12 {
                var comps = DateComponents()
                comps.hour = cur / 60
                comps.minute = cur % 60
                self.schedule(
                    id: "\(self.eveningPrefix)\(idx)",
                    title: "知行晚间复盘",
                    body: "抽 2 分钟记录今天的完成情况吧",
                    components: comps
                )
                cur += step
                idx += 1
            }
        }
    }

    private func parseMinutes(_ raw: String) -> Int? {
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2 else { return nil }
        return parts[0] * 60 + parts[1]
    }

    private func schedule(id: String, title: String, body: String, components: DateComponents) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        let req = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        center.add(req, withCompletionHandler: nil)
    }
}
