import AppKit
import Darwin

/// Settings › Advanced › "Intercept Finder activations (experimental)": the per-user
/// LaunchAgent that turns Finder's activation into rustyfiles. `NSWorkspace` reports
/// activation after it happens and is not Dock specific, so this reacts once Finder is
/// already in front. With Finder automation consent it also closes Finder windows and
/// forwards their folders. The second switch asks for one more hide shortly after,
/// which is best effort and may still let
/// Finder flash briefly.
@MainActor
enum FinderDockWatch {
    static let finderBundleID = "com.apple.finder"
    private static var active: Watcher?

    /// `RustyFiles --finder-watch`: headless, run by the LaunchAgent or by hand.
    static func run() -> Never {
        if ProcessInfo.processInfo.environment["RF_NOFERRY"] != nil { exit(0) }
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        let watcher = Watcher()
        active = watcher
        NSWorkspace.shared.notificationCenter.addObserver(
            watcher, selector: #selector(Watcher.didActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        app.run()
        exit(0)
    }

    @MainActor
    final class Watcher: NSObject {
        private var nextAllowed = 0.0
        private var retryPending = false
        private var launchInFlight = false
        private var pendingOpenURLs: [URL] = []
        private var forwardingInFlight = false
        private var forwardAgain = false

        @objc func didActivate(_ note: Notification) {
            // A bootout failure or a manual --finder-watch run must not keep intercepting
            // while the setting says off.
            guard AppSettings.finderDockIntercept,
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.bundleIdentifier == FinderDockWatch.finderBundleID
            else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now >= nextAllowed else { return }
            nextAllowed = now + 0.5
            _ = app.hide()
            activateRustyFiles()
            if !retryPending {
                retryPending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.retryPending = false
                        guard let front = NSWorkspace.shared.frontmostApplication,
                            front.bundleIdentifier == FinderDockWatch.finderBundleID
                        else { return }
                        if AppSettings.finderFlashReduction { _ = front.hide() }
                        self.activateRustyFiles()
                    }
                }
            }
            // The timer is armed first because NSAppleScript reenters this run loop while it
            // waits for automation consent.
            forwardFinderWindows()
        }

        /// The watcher is the same app bundle: bring an existing regular instance forward,
        /// or create one without mistaking this headless process for a running window.
        private func activateRustyFiles(urls: [URL] = []) {
            // The first activation can still be launching the regular copy when Finder windows
            // finish forwarding. Queue their folders instead of starting a second instance.
            if launchInFlight {
                for url in urls where !pendingOpenURLs.contains(url) { pendingOpenURLs.append(url) }
                return
            }
            let me = ProcessInfo.processInfo.processIdentifier
            let id = Bundle.main.bundleIdentifier ?? "com.rustyfiles.mac"
            let running = NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == id && $0.processIdentifier != me
                    && $0.activationPolicy == .regular && !$0.isTerminated
            }
            let config = NSWorkspace.OpenConfiguration()
            // An existing windowless copy needs LaunchServices' reopen event, not only activation;
            // without one the app can come forward with no window. A second watcher has the same
            // bundle identifier, so only a regular-interface process counts as already running.
            config.createsNewApplicationInstance = !running
            config.activates = true
            if urls.isEmpty {
                launchInFlight = true
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
                    } catch {
                        Log.write("Finder watch: could not open rustyfiles: \(error.localizedDescription)")
                    }
                    self.launchInFlight = false
                    let queued = self.pendingOpenURLs
                    self.pendingOpenURLs = []
                    if !queued.isEmpty { self.activateRustyFiles(urls: queued) }
                }
            } else {
                NSWorkspace.shared.open(urls, withApplicationAt: Bundle.main.bundleURL, configuration: config) { _, error in
                    if let error { Log.write("Finder watch: could not forward Finder folders: \(error.localizedDescription)") }
                }
            }
        }

        /// Closes Finder's windows and forwards their target folders. Finder automation needs the
        /// user's macOS consent; without it this best-effort experiment just leaves the windows alone.
        /// NSAppleScript is main-thread only. That is safe here: this process is the headless
        /// watcher, so waiting for Finder cannot freeze the regular app's interface.
        private func forwardFinderWindows() {
            // Executing a script lets the main run loop reenter; do not nest another copy,
            // but run once more afterward for a window that appeared during the first script.
            guard !forwardingInFlight else {
                forwardAgain = true
                return
            }
            forwardingInFlight = true
            defer {
                forwardingInFlight = false
                if forwardAgain {
                    forwardAgain = false
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.forwardFinderWindows() }
                    }
                }
            }
            let source = """
            tell application "Finder"
                set folderPaths to {}
                repeat with finderWindow in windows
                    try
                        set folderPath to POSIX path of (target of finderWindow as alias)
                        close finderWindow
                        copy folderPath to end of folderPaths
                    end try
                end repeat
                return folderPaths
            end tell
            """
            var error: NSDictionary?
            guard let script = NSAppleScript(source: source) else { return }
            let result = script.executeAndReturnError(&error)
            if let error {
                Log.write("Finder watch: Finder windows not forwarded: \(error)")
                return
            }
            var urls: [URL] = []
            guard result.numberOfItems > 0 else { return }
            for index in 1...result.numberOfItems {
                if let path = result.atIndex(index)?.stringValue {
                    urls.append(URL(fileURLWithPath: path))
                }
            }
            guard !urls.isEmpty else { return }
            activateRustyFiles(urls: urls)
        }
    }
}

/// The LaunchAgent behind the Finder activation switch: a per-user plist in
/// ~/Library/LaunchAgents, loaded with launchctl bootstrap and unloaded with bootout.
/// Nothing needs administrator rights or changes a system setting. A translocated app cannot give a useful
/// path to launchd, so it is logged and skipped instead of failing at launch.
@MainActor
enum FinderDockWatchAgent {
    static let label = "com.rustyfiles.mac.finder-watch"
    private static let queue = DispatchQueue(label: "rustyfiles.finder-watch-agent")

    static var executableURL: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    }

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var translocated: Bool {
        executableURL.path.contains("/AppTranslocation/") || Bundle.main.bundleURL.path.contains("/AppTranslocation/")
    }

    /// Called on app launch, so an enabled agent is rewritten or repaired. Development copies
    /// (RF_NOFERRY) never touch the signed-in user's real LaunchAgents.
    static func sync() {
        guard ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil else { return }
        if AppSettings.finderDockIntercept { install() } else { remove() }
    }

    static func install() {
        let isTranslocated = translocated
        let executablePath = executableURL.path
        let plistPath = plistURL
        let label = Self.label
        queue.async {
            guard !isTranslocated else {
                Log.write("Finder watch: not installed while the app is translocated (\(executablePath))")
                return
            }
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [executablePath, "--finder-watch"],
                "RunAtLoad": true,
                "KeepAlive": true,
            ]
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                if (try? Data(contentsOf: plistPath)) == data,
                    launchctl(["print", "gui/\(getuid())/\(label)"]) == 0 {
                    // In particular, the regular copy the watcher just opened must not boot the watcher out.
                    return
                }
                try FileManager.default.createDirectory(at: plistPath.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: plistPath, options: .atomic)
            } catch {
                Log.write("Finder watch: could not write \(plistPath.path): \(error.localizedDescription)")
                return
            }
            _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
            let status = launchctl(["bootstrap", "gui/\(getuid())", plistPath.path])
            if status != 0 { Log.write("Finder watch: launchctl bootstrap failed (\(status))") }
        }
    }

    static func remove() {
        let plistPath = plistURL
        let label = Self.label
        queue.async {
            // The plist can be missing while an older job is still loaded; check launchd itself.
            if launchctl(["print", "gui/\(getuid())/\(label)"]) == 0 {
                let status = launchctl(["bootout", "gui/\(getuid())/\(label)"])
                if status != 0 { Log.write("Finder watch: launchctl bootout failed (\(status))") }
            }
            guard FileManager.default.fileExists(atPath: plistPath.path) else { return }
            do {
                try FileManager.default.removeItem(at: plistPath)
            } catch {
                Log.write("Finder watch: could not remove \(plistPath.path): \(error.localizedDescription)")
            }
        }
    }

    /// launchctl can wait on launchd: it belongs on the agent queue, not the interface thread.
    nonisolated private static func launchctl(_ arguments: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            Log.write("Finder watch: launchctl \(arguments.first ?? ""): \(error.localizedDescription)")
            return -1
        }
    }
}
