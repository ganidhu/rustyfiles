import AppKit
import Darwin

/// Settings › Advanced › "Let scripts read the open folders" (Windows' state_api.rs, issue 690):
/// the open windows, their tabs, each tab's folder and selection, for the user's own scripts,
/// read-only and off by default. The running app answers on a Unix socket only this user can
/// open; `RustyFiles --state` asks it and prints the answer:
///
///     {"version":1,"windows":[{"active":true,"active_tab":0,"tabs":[{"path":"/Users/me","kind":"folder","selection":["/Users/me/a.txt"]}]}]}
///
/// A tab in dual pane gives its two panes as `path`/`selection` (the active one) and
/// `other_path`/`other_selection`. A tab that is not a folder (Home, Settings, Disk usage) has
/// `"kind"` saying so and a `path` of null (a search gives the folder it searches).
enum StateAPI {
    /// The most selected paths given per pane: a whole disk selected must not make an answer of hundreds of megabytes.
    static let selectionMost = 10_000

    nonisolated static var socketPath: String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("rustyfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("state.sock").path
        // a socket's path has a short limit (104 bytes): a very long home folder uses the user's own temporary folder
        return path.utf8.count < 100 ? path : (NSTemporaryDirectory() as NSString).appendingPathComponent("rustyfiles-state.sock")
    }

    nonisolated static func unixAddress(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        return a
    }

    // MARK: the command line: `RustyFiles --state`

    /// Asks the running rustyfiles and prints its answer; 1 when none answers.
    nonisolated static func cliMain() -> Int32 {
        let fail = { (s: String) -> Int32 in
            FileHandle.standardError.write(Data((s + "\n").utf8))
            return 1
        }
        guard var a = unixAddress(socketPath) else { return fail("rustyfiles: the state socket's path is too long") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return fail("rustyfiles: no socket") }
        defer { close(fd) }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else {
            return fail("rustyfiles is not running, or Settings › Advanced › “Let scripts read the open folders” is off.")
        }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        guard !out.isEmpty else { return fail("rustyfiles did not answer") }
        FileHandle.standardOutput.write(out)
        FileHandle.standardOutput.write(Data("\n".utf8))
        return 0
    }

    // MARK: the running app

    @MainActor private static var serving = false
    @MainActor private static var observing = false

    /// Follows the setting: the socket is opened the first time it is on, and answers only while it is.
    @MainActor static func apply() {
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(forName: .rfSettingsChanged, object: nil, queue: .main) { note in
                guard AppSettings.changedKey(note) == "scriptState" else { return }
                MainActor.assumeIsolated { apply() }
            }
        }
        guard AppSettings.scriptState, !serving else { return }
        let path = socketPath
        guard var a = unixAddress(path) else { return Log.write("state API: the socket's path is too long") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        unlink(path)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        // only this user's programs may connect
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            return Log.write("state API: the socket could not be opened")
        }
        serving = true
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                // a client gone before reading must not end the app with SIGPIPE (issue 1280): the write just fails
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let text = DispatchQueue.main.sync { MainActor.assumeIsolated { answer() } }
                let data = Array(text.utf8)
                var sent = 0
                while sent < data.count {
                    let n = data[sent...].withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
                    if n <= 0 { break }
                    sent += n
                }
                close(c)
            }
        }
    }

    @MainActor static func answer() -> String {
        guard AppSettings.scriptState else { return #"{"version":1,"enabled":false}"# }
        let windows = AppDelegate.shared.controllers.map { $0.scriptState() }
        let body: [String: Any] = ["version": 1, "windows": windows]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys]) else { return #"{"version":1,"error":"no answer"}"# }
        return String(decoding: data, as: UTF8.self)
    }
}

extension AppSettings {
    /// Settings › Advanced › Let scripts read the open folders (`RustyFiles --state`).
    static var scriptState: Bool {
        get { UserDefaults.standard.bool(forKey: "scriptState") }
        set {
            UserDefaults.standard.set(newValue, forKey: "scriptState")
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "scriptState"])
        }
    }
}
