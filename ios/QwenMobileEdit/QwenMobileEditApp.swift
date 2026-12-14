import SwiftUI
import UIKit
import UserNotifications

@main
struct QwenMobileEditApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let notificationDelegate = ForegroundNotificationDelegate()

    init() {
        UITestSeed.applyIfRequested()
        UNUserNotificationCenter.current().delegate = notificationDelegate
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        BackgroundWaiter.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// 默认前台不弹通知横幅,这里让 App 在前台时也能看到提醒。
final class ForegroundNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

// App 被系统在后台唤醒去处理后台下载任务的结果时,要把系统给的回调存下来,处理完再调用。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundWaiter.shared.systemCompletionHandler = completionHandler
        BackgroundWaiter.shared.activate()
    }
}

// 生图完成/出错时发本地通知,App 在后台或锁屏也能提醒。
// 前台轮询和后台等待两条路都会走到这里,按任务 ID 去重,同一个任务只提醒一次。
enum NotificationHelper {
    private static let lock = NSLock()
    private static let seenKey = "notified_task_ids"

    static func notify(taskId: String, title: String, body: String) {
        lock.lock()
        var seen = UserDefaults.standard.stringArray(forKey: seenKey) ?? []
        if seen.contains(taskId) {
            lock.unlock()
            return
        }
        seen.append(taskId)
        UserDefaults.standard.set(Array(seen.suffix(50)), forKey: seenKey)
        lock.unlock()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
