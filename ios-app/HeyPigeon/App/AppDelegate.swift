// UIKit's doorway for the two things SwiftUI's App cannot receive on its
// own: APNs device tokens and silent pushes. Everything else stays in
// HeyPigeonApp / AppModel.
//
// The push itself carries no mail (relay/README.md): `{aps:
// {content-available: 1}, email, historyId}`. We wake, run one delta sync
// for that account through the Rust core, and compose any notification
// from what the sync brought in — the same path the desktop takes.

import UIKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Mark Done · Remind Me in 1 Hour · Reply under a new-mail banner.
        NewMailNotifier.registerActions()
        return true
    }

    // MARK: APNs registration

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await AppModel.current?.push.tokenReceived(hex) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppModel.current?.push.registrationFailed(error.localizedDescription)
    }

    // MARK: Silent push → delta sync → local notification

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard let model = AppModel.current else {
            completionHandler(.noData)
            return
        }
        let email = userInfo["email"] as? String
        Task {
            let result = await NewMailNotifier.handle(email: email, model: model)
            completionHandler(result)
        }
    }

    // MARK: Notification taps and buttons → the thread, or the action
    //
    // UNUserNotificationCenterDelegate calls back off the main actor with
    // non-Sendable arguments, so these two stay nonisolated: pull out the
    // one String needed, answer the system, then hop to the model.

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let threadId = userInfo["threadId"] as? String
        // A digest carries its threads instead of one
        // (docs/specs/notification-digest.md R15).
        let digest = userInfo[DigestScheduler.threadIdsKey] as? [String]
        let digestSummary = userInfo[DigestScheduler.summaryKey] as? String
        let action = response.actionIdentifier
        completionHandler()
        if let digest {
            guard action == UNNotificationDefaultActionIdentifier else { return }
            Task { @MainActor in
                guard let model = try? await IntentSupport.model() else { return }
                model.openDigest(threadIds: digest, summary: digestSummary)
            }
            return
        }
        guard let threadId else { return }
        Task { @MainActor in
            // A button pressed with the app not running starts it in the
            // background: wait for the model, as the intents do.
            guard let model = try? await IntentSupport.model() else { return }
            await NewMailNotifier.perform(action, threadId: threadId, model: model)
        }
    }

    /// A reminder shows in front too — the user asked to be interrupted at
    /// that time. New-mail banners stay silent while the app is in front:
    /// the list is live, and the badge follows the sync.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let isReminder = notification.request.identifier.hasPrefix(ReminderScheduler.prefix)
        completionHandler(isReminder ? [.banner, .list, .sound, .badge] : [])
    }
}
