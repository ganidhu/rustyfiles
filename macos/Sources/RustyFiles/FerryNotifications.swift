import AppKit
import UserNotifications

/// Ferry's notifications (the Windows app's toasts): a question with its two answers as
/// buttons (clicking the notification itself moves the question into Ferry's window), and
/// "<name> sent you files" when files arrive (clicking it shows them).
@MainActor
final class FerryNotifications: NSObject, @preconcurrency UNUserNotificationCenterDelegate {
    static let shared = FerryNotifications()

    /// Notifications may be shown (asked for once, when Ferry first starts).
    private(set) var allowed = false
    private var isSetUp = false
    private let center = UNUserNotificationCenter.current()

    private enum ID {
        static let offer = "ferry.offer", pairing = "ferry.pairing", arrived = "ferry.arrived"
        static let dmg = "dmg.install"
        static let yes = "yes", no = "no"
    }

    func setUp() {
        guard !isSetUp else { return }
        isSetUp = true
        center.delegate = self
        let accept = UNNotificationAction(identifier: ID.yes, title: String(localized: "Accept"), options: [])
        let deny = UNNotificationAction(identifier: ID.no, title: String(localized: "Deny"), options: [.destructive])
        let pair = UNNotificationAction(identifier: ID.yes, title: String(localized: "Pair"), options: [])
        let cancel = UNNotificationAction(identifier: ID.no, title: String(localized: "Cancel"), options: [])
        let install = UNNotificationAction(identifier: ID.yes, title: String(localized: "Install"), options: [])
        let notNow = UNNotificationAction(identifier: ID.no, title: String(localized: "Cancel"), options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: ID.offer, actions: [accept, deny], intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: ID.pairing, actions: [pair, cancel], intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: ID.arrived, actions: [], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: ID.dmg, actions: [install, notNow], intentIdentifiers: [], options: [.customDismissAction]),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in FerryNotifications.shared.allowed = granted }
        }
    }

    func ask(_ q: FerryQuestions.Question, id: UUID) {
        let content = UNMutableNotificationContent()
        // the AirDrop sound is played by FerrySound; a second sound would be noise
        content.userInfo = ["question": id.uuidString]
        // the question stays until it is answered (an alert, where the user lets it be one)
        content.interruptionLevel = .timeSensitive
        switch q {
        case .offer(let o):
            content.categoryIdentifier = ID.offer
            content.title = String(localized: "\(o.fromName) wants to send you files")
            let what = o.names.count == 1 ? o.names[0] : (o.fileCount == 1 ? String(localized: "1 item") : String(localized: "\(Int(o.fileCount)) items"))
            content.body = "\(what) · \(formatSize(bytes: o.totalBytes))"
                + (o.trusted ? "" : "\n" + String(localized: "Unpaired device: its name can’t be verified"))
        case .pairing(_, let name, let code):
            content.categoryIdentifier = ID.pairing
            content.title = String(localized: "Pair: \(name)")
            let grouped = code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
            content.body = String(localized: "Code \(grouped). Make sure both devices show the same code.")
        }
        center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
    }

    func withdraw(_ id: UUID) {
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        center.removePendingNotificationRequests(withIdentifiers: [id.uuidString])
    }

    /// Permission can change in System Settings after the first request, so prompts check the
    /// current settings rather than trusting the first answer forever. The check is bounded: if
    /// the system does not answer, the last known answer lets the prompt go ahead, because a
    /// notification question that never finishes must not stop the caller from asking another way.
    func refreshAuthorization() async -> Bool {
        let last = allowed
        let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer = OnceResume(continuation)
            center.getNotificationSettings { settings in
                answer.resume(settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { answer.resume(last) }
        }
        allowed = granted
        return granted
    }

    /// The experimental disk image installer asks before touching a new .dmg in Downloads.
    /// The snapshot travels with the notification: an answer after a restart still knows what was approved.
    func askDmgInstall(candidate: DownloadsDmgInstaller.Candidate, id: UUID) {
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "dmg": id.uuidString,
            "dmgPath": candidate.url.path,
            "dmgSize": NSNumber(value: candidate.size),
            "dmgModified": NSNumber(value: candidate.modified?.timeIntervalSince1970 ?? 0),
        ]
        content.categoryIdentifier = ID.dmg
        content.interruptionLevel = .timeSensitive
        content.title = String(localized: "Install “\(candidate.url.lastPathComponent)”?")
        content.body = String(localized: "A new disk image is in Downloads. Approve to copy the app inside to Applications, unmount the image and move the DMG to the Trash.")
        center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
    }

    func arrived(from name: String, paths: [String]) {
        guard allowed else { return }
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = ID.arrived
        content.title = String(localized: "\(name) sent you files")
        content.body = paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        content.userInfo = ["paths": paths]
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Shown even while rustyfiles is in front (the question matters more than the app's focus).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let raw = info["dmg"] as? String, let id = UUID(uuidString: raw) {
            let path = info["dmgPath"] as? String
            let size = (info["dmgSize"] as? NSNumber)?.int64Value
            let modified = (info["dmgModified"] as? NSNumber)?.doubleValue
            switch response.actionIdentifier {
            case ID.yes: DownloadsDmgInstaller.shared.answer(id, approved: true, path: path, size: size, modified: modified)
            case ID.no, UNNotificationDismissActionIdentifier:
                DownloadsDmgInstaller.shared.answer(id, approved: false, path: path, size: size, modified: modified)
            case UNNotificationDefaultActionIdentifier:
                DownloadsDmgInstaller.shared.reopen(id, path: path, size: size, modified: modified)
            default: break
            }
        } else if let raw = info["question"] as? String, let id = UUID(uuidString: raw) {
            switch response.actionIdentifier {
            case ID.yes: FerryQuestions.shared.answer(id, true)
            case ID.no: FerryQuestions.shared.answer(id, false)
            case UNNotificationDismissActionIdentifier: break
            default: FerryQuestions.shared.moveToWindow(id)
            }
        } else if let paths = info["paths"] as? [String], let first = paths.first {
            // show what arrived: its folder in a rustyfiles window, the first item selected
            let url = URL(fileURLWithPath: first)
            AppDelegate.shared.application(NSApp, open: [url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent)])
            NSApp.activate()
        }
        completionHandler()
    }
}

/// Resumes a continuation once; a late answer (from the system, or the timeout) is ignored.
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func resume(_ value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}
