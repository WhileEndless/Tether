import AppKit
import UserNotifications
import SessionKit

/// Turns notifications from terminal programs (OSC 9/777/99, the bell) into macOS notifications
/// when their tab is not being looked at. Clicking one brings that tab to the front.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    private var lastPosted: [UUID: Date] = [:]
    private var authorized: Bool?

    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// A program asked for attention in `session`.
    func attention(_ attention: TerminalSession.Attention, in session: TerminalSession) {
        let settings = AppModel.shared.settings
        switch attention {
        case .message(let n): guard n.fromAgent || settings.notifyFromPrograms else { session.clearAttention(); return }
        case .bell: guard settings.notifyOnBell else { session.clearAttention(); return }
        }
        // The tab is in front of the user: nothing to tell.
        if session.isOnScreen, NSApp.isActive, NSApp.keyWindow != nil {
            session.clearAttention()
            return
        }
        // A burst (a bell after a message, a chatty program) is one notification.
        if let last = lastPosted[session.id], Date().timeIntervalSince(last) < 3 { return }
        lastPosted[session.id] = Date()
        let content = UNMutableNotificationContent()
        let host = session.descriptor.target.displayName
        // While Tether is locked, or its recordings are encrypted, what programs print stays out of
        // Notification Center (it keeps what it shows, and shows it on the lock screen).
        let withheld = AppLock.shared.isLocked || settings.encryptRecordings
        switch attention {
        case _ where session.descriptor.isPrivate:
            // Notification Center keeps what it shows: a private tab's text is not given to it.
            content.title = "Private tab"
            content.body = "A program wants your attention"
        case _ where withheld:
            content.title = "Tether"
            content.subtitle = host
            content.body = "A program in a tab wants your attention"
        case .message(let n):
            content.title = n.title ?? session.displayTitle
            content.subtitle = n.title == nil ? host : "\(session.displayTitle) — \(host)"
            content.body = n.body
        case .bell:
            content.title = session.displayTitle
            content.subtitle = host
            content.body = "Wants your attention (bell)"
        }
        content.sound = .default
        content.threadIdentifier = session.id.uuidString
        content.userInfo = ["session": session.id.uuidString]
        Task {
            let center = UNUserNotificationCenter.current()
            if authorized == nil {
                authorized = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            }
            guard authorized == true else { return }
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// A paste or upload in a file manager ended while Tether was not in front (no file names: the
    /// count, the folder and the server, as the file manager's own notice says).
    func fileWorkEnded(_ text: String, on host: String, failed: Bool) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = failed ? "File transfer did not finish" : "Files pasted"
        content.subtitle = host
        content.body = text
        content.threadIdentifier = "tether-files"
        Task {
            let center = UNUserNotificationCenter.current()
            if authorized == nil {
                authorized = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            }
            guard authorized == true else { return }
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// A tab the user closed while its server could not be reached: the server answers now and its
    /// session still runs there. Clicking it shows the tab; ending it stays the user's choice.
    func stillRunning(_ session: TerminalSession) {
        let content = UNMutableNotificationContent()
        content.title = "Still running on \(session.descriptor.target.displayName)"
        // A tab's title can come from what runs in it: kept out of Notification Center as for any
        // other notification while Tether is locked, recordings are encrypted, or the tab is private.
        let withheld = AppLock.shared.isLocked || AppModel.shared.settings.encryptRecordings || session.descriptor.isPrivate
        let name = withheld ? "a tab" : "\u{201C}\(session.displayTitle)\u{201D}"
        content.body = "You closed \(name) while the server could not be reached. It is still running there: open it, or end it from the sidebar."
        content.threadIdentifier = session.id.uuidString
        content.userInfo = ["session": session.id.uuidString]
        Task {
            let center = UNUserNotificationCenter.current()
            if authorized == nil {
                authorized = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            }
            guard authorized == true else { return }
            try? await center.add(UNNotificationRequest(identifier: "tether-still-running-" + session.id.uuidString, content: content, trigger: nil))
        }
    }

    /// A newer Tether was found (`ready`: built, installed only with Restart to Update).
    func updateAvailable(_ version: String, ready: Bool) {
        let content = UNMutableNotificationContent()
        content.title = ready ? "Tether \(version) is ready" : "Tether \(version) is available"
        content.body = ready ? "Install it with Restart to Update (Settings ▸ General) when you are ready; nothing is installed before."
            : "Settings ▸ General ▸ Updates has the release page."
        content.userInfo = ["update": version]
        Task {
            let center = UNUserNotificationCenter.current()
            if authorized == nil {
                authorized = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            }
            guard authorized == true else { return }
            try? await center.add(UNNotificationRequest(identifier: "tether-update", content: content, trigger: nil))
        }
    }

    /// The tab was looked at: its notifications are no longer news.
    func seen(_ session: TerminalSession) {
        session.clearAttention()
        let thread = session.id.uuidString
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered.filter { $0.request.content.threadIdentifier == thread }.map(\.request.identifier)
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["session"] as? String).flatMap(UUID.init(uuidString:))
        let update = response.notification.request.content.userInfo["update"] != nil
        Task { @MainActor in
            if update { NSApp.activate(); Updater.shared.showWindow() }
            if let id { Self.bringToFront(id) }
            completionHandler()
        }
    }

    /// Shown even while Tether is active (the tab may be in the background or another window).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    private static func bringToFront(_ id: UUID) {
        let model = AppModel.shared
        NSApp.activate()
        guard let session = model.sessions.session(id) else { return }
        if !model.workspaces.focus(id), let state = model.workspaces.frontState {
            state.show(session)
        }
    }
}
