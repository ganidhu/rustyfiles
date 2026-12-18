import AppKit
import Darwin

enum FinderDockOpenState {
    case open
    case closed
    case pending
    case unknown
}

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
    private static let handoffQueue = DispatchQueue(label: "rustyfiles.finder-handoff", attributes: .concurrent)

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
        private var restoresInFlight = 0
        private var restoreSuppressedUntil = 0.0
        private var rollbackActivationPending = false

        @objc func didActivate(_ note: Notification) {
            // A bootout failure or a manual --finder-watch run must not keep intercepting
            // while the setting says off.
            guard AppSettings.finderDockIntercept,
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.bundleIdentifier == FinderDockWatch.finderBundleID
            else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // Reopening a failed handoff activates Finder too. Ignore that one activation,
            // then intercept normally again instead of suppressing everything that follows.
            if now < restoreSuppressedUntil {
                if rollbackActivationPending {
                    rollbackActivationPending = false
                    return
                }
                if restoresInFlight > 0 { return }
            } else {
                restoresInFlight = 0
                rollbackActivationPending = false
            }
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
                    var launched = false
                    do {
                        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
                        launched = true
                    } catch {
                        Log.write("Finder watch: could not open rustyfiles: \(error.localizedDescription)")
                    }
                    self.launchInFlight = false
                    let queued = self.pendingOpenURLs
                    self.pendingOpenURLs = []
                    if !queued.isEmpty {
                        if launched { self.activateRustyFiles(urls: queued) } else { self.expectOpen(queued, seconds: 2) }
                    }
                }
            } else {
                NSWorkspace.shared.open(urls, withApplicationAt: Bundle.main.bundleURL, configuration: config) { [weak self] _, error in
                    if let error { Log.write("Finder watch: could not forward Finder folders: \(error.localizedDescription)") }
                    let failed = error != nil
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.expectOpen(urls, seconds: failed ? 2 : 12)
                        }
                    }
                }
            }
        }

        /// After a window is closed, checks that some rustyfiles pane really has its folder.
        /// If not, Finder gets the folder back instead of leaving the user with neither window.
        private func expectOpen(_ urls: [URL], seconds: TimeInterval) {
            for url in urls {
                FinderDockWatch.handoffQueue.async { [weak self] in
                    var state = FinderDockOpenState.pending
                    let started = Date()
                    let deadline = started.addingTimeInterval(seconds)
                    // Polling covers the event's delivery too: the regular copy may need a
                    // moment before the handed-off folder appears in one of its windows. A
                    // tab whose listing is still in progress is not a failed handoff, even
                    // when it is slow, so pending answers are not rolled back.
                    while state == .pending || state == .unknown {
                        state = FinderDockHandoff.askOpen(url)
                        // A missing tab in the first moment can mean the open event is still
                        // crossing to the regular copy, not that it failed.
                        if state == .closed, Date().timeIntervalSince(started) < 1 { state = .pending }
                        if state == .unknown, Date() >= deadline { break }
                        guard state == .pending || state == .unknown else { break }
                        Thread.sleep(forTimeInterval: state == .unknown ? min(1, deadline.timeIntervalSinceNow) : 1)
                    }
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, state == .closed || state == .unknown else { return }
                            self.restoreInFinder(url)
                        }
                    }
                }
            }
        }

        private func restoreInFinder(_ url: URL) {
            let now = ProcessInfo.processInfo.systemUptime
            restoresInFlight += 1
            restoreSuppressedUntil = max(restoreSuppressedUntil, now + 5)
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != FinderDockWatch.finderBundleID {
                rollbackActivationPending = true
            }
            let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: finder, configuration: config) { [weak self] _, error in
                if let error { Log.write("Finder watch: could not reopen \(url.path) in Finder: \(error.localizedDescription)") }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.restoresInFlight = max(0, self.restoresInFlight - 1)
                    }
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
            var unique: [URL] = []
            for url in urls where !unique.contains(url) { unique.append(url) }
            guard !unique.isEmpty else { return }
            activateRustyFiles(urls: unique)
        }
    }
}

/// The regular app's side of the handoff check: a tiny user-only Unix socket that answers
/// whether a folder is open in a rustyfiles pane or was just handed to one. The watcher
/// uses it before deciding whether a closed Finder window has to be reopened.
@MainActor
enum FinderDockHandoff {
    private static var serving = false
    private static var openedPaths: [String: Date] = [:]

    nonisolated static var socketPath: String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("rustyfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("finder-watch.sock").path
        return path.utf8.count < 100 ? path : (NSTemporaryDirectory() as NSString).appendingPathComponent("rustyfiles-finder-watch.sock")
    }

    /// Starts answering while the experimental watcher is enabled. Development copies
    /// (RF_NOFERRY) do not answer for the user's real windows.
    static func apply() {
        guard AppSettings.finderDockIntercept, !serving,
            ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil
        else { return }
        let path = socketPath
        guard var a = StateAPI.unixAddress(path) else {
            Log.write("Finder watch: the handoff socket's path is too long")
            return
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        unlink(path)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            Log.write("Finder watch: the handoff socket could not be opened")
            return
        }
        serving = true
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                var tv = timeval(tv_sec: 1, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var bytes: [UInt8] = []
                var byte: UInt8 = 0
                while bytes.count < 4096 {
                    let n = read(c, &byte, 1)
                    if n <= 0 || byte == 10 { break }
                    bytes.append(byte)
                }
                let encoded = String(decoding: bytes, as: UTF8.self)
                let path = Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let state = DispatchQueue.main.sync { MainActor.assumeIsolated { openState(path: path) } }
                let reply: [UInt8]
                switch state {
                case .open: reply = [49, 10]
                case .closed: reply = [48, 10]
                case .pending, .unknown: reply = [50, 10]
                }
                _ = writeAll(c, bytes: reply)
                close(c)
            }
        }
    }

    /// The regular app calls this once a folder has been listed successfully. Remembering it
    /// briefly means a person closing that new tab during the check is not mistaken for a
    /// handoff that never happened.
    static func noteOpened(_ url: URL) {
        guard AppSettings.finderDockIntercept else { return }
        let now = Date()
        openedPaths = openedPaths.filter { now.timeIntervalSince($0.value) < 15 }
        openedPaths[key(for: url)] = now
    }

    private static func key(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    /// The watcher's question, asked on its handoff queue rather than the interface thread.
    /// An unreachable or slow answer is unknown, not proof that the handoff failed.
    nonisolated static func askOpen(_ url: URL) -> FinderDockOpenState {
        guard var a = StateAPI.unixAddress(socketPath) else { return .unknown }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { return .unknown }
        let question = Array((Data(url.standardizedFileURL.path.utf8).base64EncodedString() + "\n").utf8)
        guard writeAll(fd, bytes: question) else { return .unknown }
        var answer: UInt8 = 0
        guard read(fd, &answer, 1) == 1 else { return .unknown }
        if answer == 49 { return .open }
        if answer == 48 { return .closed }
        if answer == 50 { return .pending }
        return .unknown
    }

    @MainActor private static func openState(path: String) -> FinderDockOpenState {
        guard AppSettings.finderDockIntercept, !path.isEmpty else { return .closed }
        var present = false
        var waiting = false
        for controller in AppDelegate.shared.controllers {
            let state = controller.folderState(path: path)
            if state.loaded { return .open }
            present = present || state.present
            waiting = waiting || (state.present && !state.failed)
        }
        let now = Date()
        openedPaths = openedPaths.filter { now.timeIntervalSince($0.value) < 15 }
        let url = URL(fileURLWithPath: path)
        if openedPaths[key(for: url)] != nil { return .open }
        guard present else { return .closed }
        return waiting ? .pending : .closed
    }

    nonisolated private static func writeAll(_ fd: Int32, bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return false }
            sent += n
        }
        return true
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
