import AppKit
import Darwin
import UserNotifications

extension AppSettings {
    /// Experimental: watch Downloads for new disk images and offer to install them. Off by default.
    static var installDMGsFromDownloads: Bool {
        get { UserDefaults.standard.bool(forKey: "installDMGsFromDownloads") }
        set {
            UserDefaults.standard.set(newValue, forKey: "installDMGsFromDownloads")
            DownloadsDmgInstaller.shared.settingChanged()
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "installDMGsFromDownloads"])
        }
    }
}

/// What the experimental disk image installer did, newest first, kept across launches for the
/// Settings page (`~/Library/Application Support/rustyfiles/dmg-install-log.json`).
@MainActor
final class DmgInstallLog {
    static let shared = DmgInstallLog()

    enum Outcome: String, Codable {
        case asked, declined, installed, failed
    }

    struct Entry: Codable, Equatable, Identifiable {
        var id: UUID
        var date: Date
        var dmg: String
        var app: String?
        var outcome: Outcome
        var detail: String?
    }

    private static let limit = 200
    private static let queue = DispatchQueue(label: "rustyfiles.dmg-install-log")

    let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/rustyfiles")
        .appendingPathComponent("dmg-install-log.json")

    private(set) var entries: [Entry] = []

    private init() {
        let file = self.file
        Self.queue.async {
            guard let data = try? Data(contentsOf: file) else { return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let stored = (try? decoder.decode([Entry].self, from: data)) ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Entries may already exist when the read finishes: they are newer events,
                    // so merge rather than throwing them away.
                    let ids = Set(self.entries.map(\.id))
                    self.entries += stored.filter { !ids.contains($0.id) }
                    self.entries.sort { $0.date > $1.date }
                    if self.entries.count > Self.limit { self.entries.removeLast(self.entries.count - Self.limit) }
                    self.save()
                    NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "dmgInstallLog"])
                }
            }
        }
    }

    func add(_ outcome: Outcome, dmg: URL, app: String? = nil, detail: String? = nil) {
        let entry = Entry(id: UUID(), date: Date(), dmg: dmg.lastPathComponent, app: app, outcome: outcome, detail: detail)
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
        var parts = [dmg.lastPathComponent, outcome.rawValue]
        if let app { parts.append(app) }
        if let detail { parts.append(detail) }
        Log.write("dmg installer: " + parts.joined(separator: " | "))
        NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "dmgInstallLog"])
    }

    func clear() {
        entries = []
        save()
        NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "dmgInstallLog"])
    }

    private func save() {
        let entries = self.entries
        let file = self.file
        Self.queue.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(entries) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// The file side of installing a disk image. Everything here blocks and runs off the main thread.
enum DmgInstallOps {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Installed {
        let app: String
        let warnings: [String]
    }

    /// The file itself, not only its path: a changed replacement must not be trashed as if it
    /// were the approved download.
    private struct Identity: Equatable {
        let device: UInt64
        let inode: UInt64

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            device = UInt64(info.st_dev)
            inode = UInt64(info.st_ino)
        }
    }

    static let applications = URL(fileURLWithPath: "/Applications")

    /// The mount point if `dmg` is already mounted, else nil.
    static func mountedImage(_ dmg: URL) -> URL? {
        let target = dmg.standardizedFileURL.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["info", "-plist"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let images = plist["images"] as? [[String: Any]]
        else { return nil }
        for image in images {
            guard let path = image["image-path"] as? String else { continue }
            guard URL(fileURLWithPath: path).standardizedFileURL.path == target else { continue }
            if let entities = image["system-entities"] as? [[String: Any]],
                let mount = entities.compactMap({ $0["mount-point"] as? String }).first {
                return URL(fileURLWithPath: mount)
            }
        }
        return nil
    }

    /// Mounts the image unless it is already mounted. Returns the mount point and whether this
    /// install mounted it.
    static func mountIfNeeded(_ dmg: URL) throws -> (mount: URL, mountedHere: Bool) {
        if let existing = mountedImage(dmg) { return (existing, false) }
        return (try DiskImages.attach(dmg, readOnly: true, browse: false, answerLicence: false), true)
    }

    /// The app bundles at the top of the mounted image (the Applications link is not one).
    static func apps(in mount: URL) throws -> [URL] {
        let items = try FileManager.default.contentsOfDirectory(
            at: mount, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        return items.filter { u in
            guard u.pathExtension.lowercased() == "app" else { return false }
            let values = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Copies through a hidden staging folder first: quitting halfway leaves that folder, never
    /// a partial app at the real Applications name. Its marker identifies leftovers as ours.
    private static func copyApp(_ src: URL, to dest: URL) throws {
        let fm = FileManager.default
        let markerName = ".rustyfiles-dmg-installer"
        let markerText = "rustyfiles-dmg-installer\n"
        if let items = try? fm.contentsOfDirectory(atPath: applications.path) {
            for name in items where name.hasPrefix(".rustyfiles-install-") {
                let folder = applications.appendingPathComponent(name, isDirectory: true)
                let marker = folder.appendingPathComponent(markerName)
                guard let data = try? Data(contentsOf: marker), String(data: data, encoding: .utf8) == markerText else { continue }
                try? fm.removeItem(at: folder)
            }
        }
        let staging = applications.appendingPathComponent(".rustyfiles-install-\(UUID().uuidString)", isDirectory: true)
        let temporary = staging.appendingPathComponent("app")
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            try Data(markerText.utf8).write(to: staging.appendingPathComponent(markerName))
            try fm.copyItem(at: src, to: temporary)
            try fm.moveItem(at: temporary, to: dest)
            try? fm.removeItem(at: staging)
        } catch {
            try? fm.removeItem(at: staging)
            throw Failure(message: String(localized: "Copy failed") + ": " + error.localizedDescription)
        }
    }

    static func detach(_ mount: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["detach", mount.path]
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        try p.run()
        let text = (String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure(message: text.isEmpty ? String(localized: "Unmount failed") : text)
        }
    }

    /// Mounts, copies the single app inside to Applications without overwriting an existing name,
    /// unmounts the image and moves the DMG to the Trash. Throws before changing anything when
    /// the image has no single app; after a successful copy, cleanup problems are warnings.
    static func install(_ dmg: URL) throws -> Installed {
        let identity = Identity(dmg)
        let mounted: (mount: URL, mountedHere: Bool)
        do {
            mounted = try mountIfNeeded(dmg)
        } catch {
            throw Failure(message: String(localized: "Mount failed") + ": " + error.localizedDescription)
        }
        let mount = mounted.mount
        let mountedHere = mounted.mountedHere

        do {
            guard let found = try? apps(in: mount), !found.isEmpty else {
                throw Failure(message: String(localized: "The disk image has no app to install."))
            }
            guard found.count == 1 else {
                let names = found.map(\.lastPathComponent).joined(separator: ", ")
                throw Failure(message: String(localized: "The disk image has more than one app: \(names)"))
            }

            let src = found[0]
            let fm = FileManager.default
            let stem = src.deletingPathExtension().lastPathComponent
            let ext = src.pathExtension
            let plain = applications.appendingPathComponent(src.lastPathComponent)
            let dest = fm.fileExists(atPath: plain.path) ? FileOps.unique(stem, ext: ext, in: applications) : plain
            try copyApp(src, to: dest)

            var warnings: [String] = []
            do {
                try detach(mount)
            } catch {
                let label = String(localized: "Unmount failed")
                let text = error.localizedDescription
                warnings.append(text == label ? label : label + ": " + text)
            }

            // The image is only trashed after it is unmounted, so the backing file is not
            // moved while still attached. If the file was replaced while copying, that replacement
            // is not the approved download and stays in Downloads. If Trash is unavailable, the
            // DMG is left there too.
            if warnings.isEmpty {
                if identity == nil || identity != Identity(dmg) {
                    warnings.append(String(localized: "Trash failed") + ": " + dmg.lastPathComponent)
                } else {
                    do {
                        let trashed = try FileOps.trashKeepingNoTrash([dmg])
                        if !trashed.noTrash.isEmpty {
                            warnings.append(String(localized: "Trash failed") + ": " + dmg.lastPathComponent)
                        }
                    } catch {
                        warnings.append(String(localized: "Trash failed") + ": " + error.localizedDescription)
                    }
                }
            }
            return Installed(app: dest.lastPathComponent, warnings: warnings)
        } catch {
            if mountedHere { try? detach(mount) }
            throw error
        }
    }
}

/// Settings › Advanced › Experimental: watches Downloads for finished new .dmg files, asks
/// first, then installs the app inside through `DmgInstallOps`. Nothing runs off the setting.
@MainActor
final class DownloadsDmgInstaller {
    static let shared = DownloadsDmgInstaller()

    struct Candidate: Equatable {
        let url: URL
        let size: Int64
        let modified: Date?

        var id: String {
            "\(url.standardizedFileURL.path)|\(size)|\(modified?.timeIntervalSince1970 ?? 0)"
        }
    }

    private var watcher: DirectoryWatcher?
    private var running = false
    private var seen: Set<String> = []
    private var stable: [String: (candidate: Candidate, since: Date)] = [:]
    private var scanWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var pending: [UUID: Candidate] = [:]
    private var alertQueue: [Candidate] = []
    private var alertShowing = false
    private var installing: Set<String> = []
    private let installQueue = DispatchQueue(label: "rustyfiles.dmg-installer")
    private var generation = 0
    private var baselineReady = false
    private var scanInFlight = false
    private var scanAgain = false

    private var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    func startIfEnabled() {
        if AppSettings.installDMGsFromDownloads { start() }
    }

    func settingChanged() {
        if AppSettings.installDMGsFromDownloads { start() } else { stop() }
    }

    private func start() {
        // RF_NOFERRY development copies must not install into or trash the real Downloads folder.
        guard !running, ProcessInfo.processInfo.environment["RF_NOFERRY"] == nil else { return }
        running = true
        generation += 1
        let generation = self.generation
        baselineReady = false
        scanInFlight = false
        scanAgain = false
        FerryNotifications.shared.setUp()
        let folder = downloads
        let startedAt = Date()
        stable = [:]
        seen = []
        watcher = DirectoryWatcher(url: folder) { [weak self] in
            self?.scheduleScan(after: 2.5)
        }
        guard watcher != nil else {
            running = false
            Log.write("dmg installer: could not watch \(folder.path)")
            return
        }
        // The watcher is already in place while this background snapshot is taken. Files whose
        // date is after enabling are not part of the baseline, so one arriving in that gap is scanned.
        DispatchQueue.global(qos: .utility).async {
            let baseline = Self.scanCandidates(in: folder)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.running, self.generation == generation else { return }
                    self.seen = Set(baseline.filter { ($0.modified ?? .distantPast) < startedAt }.map(\.id))
                    self.baselineReady = true
                    self.scan()
                }
            }
        }
    }

    private func stop() {
        guard running else { return }
        running = false
        generation += 1
        baselineReady = false
        scanInFlight = false
        scanAgain = false
        watcher = nil
        scanWork?.cancel()
        scanWork = nil
        retryWork?.cancel()
        retryWork = nil
        stable = [:]
        alertQueue = []
        for (id, candidate) in pending {
            FerryNotifications.shared.withdraw(id)
            DmgInstallLog.shared.add(.declined, dmg: candidate.url)
        }
        pending = [:]
    }

    nonisolated private static func candidate(at url: URL) -> Candidate? {
        guard url.pathExtension.lowercased() == "dmg", !hasPartialSidecar(url) else { return nil }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        // The prompt's URL came from a directory listing whose resource values may have been
        // prefetched. Approval is validated against a fresh URL, not those cached values.
        let fresh = URL(fileURLWithPath: url.path)
        guard let values = try? fresh.resourceValues(forKeys: keys),
            values.isRegularFile == true, values.isSymbolicLink != true
        else { return nil }
        let size = Int64(values.fileSize ?? 0)
        return Candidate(url: url, size: size, modified: values.contentModificationDate)
    }

    nonisolated private static func scanCandidates(in folder: URL) -> [Candidate] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        return urls.compactMap { candidate(at: $0) }
    }

    /// A download still writing may have left its partial-file marker beside the name.
    nonisolated private static func hasPartialSidecar(_ url: URL) -> Bool {
        let fm = FileManager.default
        for suffix in [".download", ".part", ".crdownload"] where fm.fileExists(atPath: url.path + suffix) {
            return true
        }
        return false
    }

    private func scheduleScan(after delay: TimeInterval) {
        guard running else { return }
        scanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.scan() }
        }
        scanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Scans off the interface thread; only the small candidate list crosses back to the main actor.
    private func scan() {
        guard running else { return }
        guard baselineReady else {
            scanAgain = true
            return
        }
        guard !scanInFlight else {
            scanAgain = true
            return
        }
        scanInFlight = true
        let generation = self.generation
        let folder = downloads
        DispatchQueue.global(qos: .utility).async {
            let candidates = Self.scanCandidates(in: folder)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.running, self.generation == generation else { return }
                    self.processScan(candidates)
                    self.scanInFlight = false
                    if self.scanAgain {
                        self.scanAgain = false
                        self.scan()
                    }
                }
            }
        }
    }

    /// A new .dmg is asked about only after its size and date stayed the same for two seconds.
    private func processScan(_ candidates: [Candidate]) {
        let paths = Set(candidates.map { $0.url.standardizedFileURL.path })
        stable = stable.filter { paths.contains($0.key) }
        var waiting = false
        let now = Date()
        for candidate in candidates {
            let key = candidate.url.standardizedFileURL.path
            // A direct download can sit at zero bytes for a while; keep polling it because
            // writing the file does not produce another directory event.
            if candidate.size == 0 {
                waiting = true
                continue
            }
            if seen.contains(candidate.id) { continue }
            if let entry = stable[key], entry.candidate.id == candidate.id {
                if now.timeIntervalSince(entry.since) >= 2 {
                    stable.removeValue(forKey: key)
                    seen.insert(candidate.id)
                    ask(candidate)
                } else {
                    waiting = true
                }
            } else {
                stable[key] = (candidate, now)
                waiting = true
            }
        }
        if waiting {
            retryWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.scan() }
            }
            retryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
        }
    }

    private func ask(_ candidate: Candidate) {
        Task { @MainActor in
            guard self.running else { return }
            let allowed = await FerryNotifications.shared.refreshAuthorization()
            guard self.running else { return }
            DmgInstallLog.shared.add(.asked, dmg: candidate.url)
            if allowed {
                let id = UUID()
                self.pending[id] = candidate
                FerryNotifications.shared.askDmgInstall(candidate: candidate, id: id)
            } else {
                self.showAlert(candidate)
            }
        }
    }

    /// Clicking the notification body opens rustyfiles. It is not a Cancel answer, so the same
    /// question is shown in the app instead of being lost.
    func reopen(_ id: UUID, path: String? = nil, size: Int64? = nil, modified: TimeInterval? = nil) {
        guard AppSettings.installDMGsFromDownloads else { return }
        FerryNotifications.shared.withdraw(id)
        var candidate = pending.removeValue(forKey: id)
        if candidate == nil, let path, let size {
            candidate = Candidate(
                url: URL(fileURLWithPath: path), size: size,
                modified: modified.flatMap { $0 == 0 ? nil : Date(timeIntervalSince1970: $0) })
        }
        guard let candidate else { return }
        showAlert(candidate)
    }

    private func showAlert(_ candidate: Candidate) {
        guard !alertShowing else {
            if !alertQueue.contains(candidate) { alertQueue.append(candidate) }
            return
        }
        alertShowing = true

        // Notifications are off or unavailable: ask in a sheet/alert instead, never install silently.
        let alert = NSAlert()
        alert.messageText = String(localized: "Install “\(candidate.url.lastPathComponent)”?")
        alert.informativeText = String(localized: "A new disk image is in Downloads. Approve to copy the app inside to Applications, unmount the image and move the DMG to the Trash.")
        alert.addButton(withTitle: String(localized: "Install"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons.last?.keyEquivalent = "\r"
        if let window = AppDelegate.shared.frontController?.window, window.isVisible {
            alert.beginSheetModal(for: window) { [weak self] response in
                MainActor.assumeIsolated {
                    self?.alertAnswered(candidate, approved: response == .alertFirstButtonReturn)
                }
            }
        } else {
            NSApp.activate()
            let response = alert.runModal()
            alertAnswered(candidate, approved: response == .alertFirstButtonReturn)
        }
    }

    private func alertAnswered(_ candidate: Candidate, approved: Bool) {
        alertShowing = false
        answer(candidate, approved: approved)
        if !alertQueue.isEmpty {
            let next = alertQueue.removeFirst()
            ask(next)
        }
    }

    /// Answered from the notification's Install / Cancel action. The snapshot embedded in the
    /// notification lets an answer still be understood after the app restarted.
    func answer(_ id: UUID, approved: Bool, path: String? = nil, size: Int64? = nil, modified: TimeInterval? = nil) {
        FerryNotifications.shared.withdraw(id)
        var candidate = pending.removeValue(forKey: id)
        if candidate == nil, let path, let size {
            candidate = Candidate(
                url: URL(fileURLWithPath: path), size: size,
                modified: modified.flatMap { $0 == 0 ? nil : Date(timeIntervalSince1970: $0) })
        }
        guard let candidate else { return }
        answer(candidate, approved: approved)
    }

    private func answer(_ candidate: Candidate, approved: Bool) {
        guard AppSettings.installDMGsFromDownloads, approved else {
            DmgInstallLog.shared.add(.declined, dmg: candidate.url)
            return
        }
        let key = candidate.url.standardizedFileURL.path
        guard !installing.contains(key) else { return }
        installing.insert(key)
        let card = StatusCenter.shared.add(
            title: String(localized: "Installing \(candidate.url.lastPathComponent)…"), folder: nil, cancel: nil)
        installQueue.async {
            let result = Result { () throws -> DmgInstallOps.Installed in
                // Approval was for this exact file snapshot: a replaced or still-changing file is not it.
                guard let current = Self.candidate(at: candidate.url),
                    current.size == candidate.size,
                    abs((current.modified?.timeIntervalSince1970 ?? 0) - (candidate.modified?.timeIntervalSince1970 ?? 0)) < 0.000001
                else { throw DmgInstallOps.Failure(message: String(localized: "The disk image changed before it could be installed.")) }
                return try DmgInstallOps.install(candidate.url)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.installing.remove(key)
                    switch result {
                    case .success(let done):
                        card.succeed(
                            message: String(localized: "Successfully installed \(done.app)"),
                            openApp: DmgInstallOps.applications.appendingPathComponent(done.app),
                            dismissAfter: 6)
                        let detail = done.warnings.isEmpty ? nil : done.warnings.joined(separator: " ")
                        DmgInstallLog.shared.add(.installed, dmg: candidate.url, app: done.app, detail: detail)
                        FileOps.notifyChanged([candidate.url.deletingLastPathComponent(), DmgInstallOps.applications])
                    case .failure(let error):
                        let message = error.localizedDescription
                        card.fail(message)
                        DmgInstallLog.shared.add(.failed, dmg: candidate.url, detail: message)
                    }
                }
            }
        }
    }
}

@MainActor
extension SettingsContent {
    static func dmgInstallerRows() -> [SettingsRow] {
        let log = DmgInstallLog.shared
        let entries: [(String, String?, NSColor?)] = log.entries.prefix(50).map { entry in
            let when = ItemDisplay.date(Int64(entry.date.timeIntervalSince1970 * 1000), style: AppSettings.dateStyle)
            var parts = [outcomeLabel(entry.outcome)]
            if let app = entry.app, !app.isEmpty { parts.append(app) }
            if let detail = entry.detail, !detail.isEmpty { parts.append(detail) }
            return (entry.dmg, when + " · " + parts.joined(separator: " · "), nil)
        }
        return [
            .section(String(localized: "Experimental")),
            .card(
                title: String(localized: "Install disk images from Downloads"),
                detail: String(localized: "Experimental: watches the Downloads folder for new disk images. Each one is installed only after you approve it: rustyfiles mounts the image, copies the app inside to Applications, unmounts it and moves the DMG to the Trash."),
                icon: "hard-drive",
                control: .toggle(get: { AppSettings.installDMGsFromDownloads }, set: { AppSettings.installDMGsFromDownloads = $0 })),
            .table(
                title: String(localized: "Disk image installs"),
                detail: log.file.path,
                icon: "scroll-text",
                entries: entries,
                empty: String(localized: "Nothing installed yet."),
                rowActions: [],
                buttons: [
                    (String(localized: "Show in folder"), {
                        let file = log.file
                        if FileManager.default.fileExists(atPath: file.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        } else {
                            NSWorkspace.shared.open(file.deletingLastPathComponent())
                        }
                    }),
                    (String(localized: "Clear"), { log.clear() }),
                ]),
        ]
    }

    private static func outcomeLabel(_ outcome: DmgInstallLog.Outcome) -> String {
        switch outcome {
        case .asked: String(localized: "Asked")
        case .declined: String(localized: "Not approved")
        case .installed: String(localized: "Installed")
        case .failed: String(localized: "Failed")
        }
    }
}
