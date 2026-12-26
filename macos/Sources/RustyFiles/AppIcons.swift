import AppKit

/// Application icons as the system resolves them for Finder (custom icons, Icon Composer icons,
/// and the generic app icon for a bundle without one), asked for off the main thread and kept by
/// path. Drawing a folder of apps otherwise asks NSWorkspace for each icon as the row is drawn;
/// a cold lookup took 44 ms on this Mac, and a list of apps is drawn on the main thread.
///
/// Kept up to 512 icons (221 real app icons measured about 23 MB, so roughly 55 MB at most). An
/// app replaced or updated is resolved again: its modification time is checked when drawing and
/// its version whenever a folder or the shelf is listed.
@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    private var store = AppIconStore<NSImage>(limit: 512)
    private var inFlight: Set<String> = []
    private var waiting: [String: [() -> Void]] = [:]
    private let queue = DispatchQueue(label: "rustyfiles.app-icons", qos: .userInitiated)
    /// The system's generic application icon, drawn while a bundle's own icon is on its way.
    let placeholder: NSImage = NSWorkspace.shared.icon(for: .application)

    /// The icon of the app at `path` when it is kept for that exact bundle (its modification time
    /// matches, when one is given, as a folder listing has it); nil otherwise.
    func icon(at path: String, modifiedMs: Int64? = nil) -> NSImage? {
        store.icon(at: path, modifiedMs: modifiedMs)
    }

    /// Resolves the icon of the app at `path` off the main thread and keeps it; `whenLoaded` runs
    /// on the main thread when the icon lands (or was replaced, the bundle having changed). A
    /// path already being resolved joins that lookup, and an unchanged bundle already kept is not
    /// asked for again.
    func request(path: String, modifiedMs: Int64? = nil, whenLoaded: (() -> Void)? = nil) {
        if let modifiedMs, let kept = store.stamp(at: path), kept.modifiedMs != modifiedMs { store.remove(path) }
        if inFlight.contains(path) {
            if let whenLoaded { waiting[path, default: []].append(whenLoaded) }
            return
        }
        inFlight.insert(path)
        if let whenLoaded { waiting[path] = [whenLoaded] }
        let kept = store.stamp(at: path)
        queue.async { [weak self] in
            let stamp = AppIconStamp.ofBundle(at: path)
            // The same bundle it was resolved for (the folder was listed again): nothing to ask.
            if let stamp, let kept, stamp == kept {
                DispatchQueue.main.async { self?.settle(path, image: nil, stamp: nil) }
                return
            }
            guard let stamp else {
                DispatchQueue.main.async { self?.settle(path, image: nil, stamp: nil) }
                return
            }
            let image = NSWorkspace.shared.icon(forFile: path)
            DispatchQueue.main.async { self?.settle(path, image: image, stamp: stamp) }
        }
    }

    /// Resolves the icons of `paths` off the main thread, one lookup each; `whenLoaded` runs on
    /// the main thread for each path whose icon landed or changed. Called when a folder or the
    /// shelf is shown, so an app updated since it was last seen gets its new icon.
    func prefetch(_ paths: [String], whenLoaded: ((String) -> Void)? = nil) {
        for path in paths {
            request(path: path) { whenLoaded?(path) }
        }
    }

    /// Resolves the icons of every `.app` in the standard Applications folders, off the main
    /// thread; called once at launch so the folder apps are kept in is ready before it is opened.
    nonisolated static func standardAppPaths() -> [String] {
        let fm = FileManager.default
        let folders = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]
        return folders.flatMap { dir in
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".app") }.map { dir + "/" + $0 }
        }
    }

    /// Forgets every icon (Advanced › Cache › Clear).
    func clear() {
        store.removeAll()
    }

    private func settle(_ path: String, image: NSImage?, stamp: AppIconStamp?) {
        inFlight.remove(path)
        let callbacks = waiting.removeValue(forKey: path) ?? []
        guard let image, let stamp else { return }
        store.put(image, at: path, stamp: stamp)
        callbacks.forEach { $0() }
    }
}
