import SwiftUI
import UserNotifications

extension Notification.Name {
    static let scrollSnapTriggerStitch = Notification.Name("scrollSnapTriggerStitch")
}

/// 监听本地通知前台到达与点击事件，点击通知后立刻触发主界面自动拼接
final class AppNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotificationDelegate()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        NotificationCenter.default.post(name: .scrollSnapTriggerStitch, object: nil)
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        NotificationCenter.default.post(name: .scrollSnapTriggerStitch, object: nil)
        completionHandler()
    }
}

@main
struct ScrollSnapApp: App {
    init() {
        UNUserNotificationCenter.current().delegate = AppNotificationDelegate.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
