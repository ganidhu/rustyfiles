import Foundation

/// What an app icon was resolved for: the bundle's modification time and version. A bundle
/// replaced or updated in place has a new stamp, and its icon is resolved again. The version is
/// read because an update written inside the bundle can leave the bundle folder's own time
/// alone (only `Contents` changes).
struct AppIconStamp: Equatable {
    var modifiedMs: Int64
    var version: String

    /// The bundle's stamp as it is on disk, or nil when it is gone.
    static func ofBundle(at path: String) -> AppIconStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        let plist = NSDictionary(contentsOfFile: path + "/Contents/Info.plist")
        let short = plist?["CFBundleShortVersionString"] as? String ?? ""
        let build = plist?["CFBundleVersion"] as? String ?? ""
        return AppIconStamp(modifiedMs: Int64(date.timeIntervalSince1970 * 1000), version: short + "/" + build)
    }
}

/// The icons kept, by bundle path, each with the stamp it was resolved for; when full the least
/// recently used goes first, so browsing many folders of apps stays bounded. No AppKit here, so
/// the rules can be checked on their own.
struct AppIconStore<Image> {
    let limit: Int
    private var images: [String: Image] = [:]
    private var stamps: [String: AppIconStamp] = [:]
    private var lru: [String] = []

    init(limit: Int = 512) {
        self.limit = max(1, limit)
    }

    var count: Int { images.count }

    func stamp(at path: String) -> AppIconStamp? { stamps[path] }

    /// The icon kept at `path`, if the bundle is still the one it was resolved for: a modification
    /// time given and different from the kept one means the bundle changed.
    mutating func icon(at path: String, modifiedMs: Int64? = nil) -> Image? {
        guard let image = images[path] else { return nil }
        if let modifiedMs, stamps[path]?.modifiedMs != modifiedMs {
            remove(path)
            return nil
        }
        touch(path)
        return image
    }

    /// Keeps `image` for `path`, resolved for `stamp`.
    mutating func put(_ image: Image, at path: String, stamp: AppIconStamp) {
        images[path] = image
        stamps[path] = stamp
        touch(path)
    }

    mutating func remove(_ path: String) {
        images[path] = nil
        stamps[path] = nil
        lru.removeAll { $0 == path }
    }

    mutating func removeAll() {
        images.removeAll()
        stamps.removeAll()
        lru.removeAll()
    }

    private mutating func touch(_ path: String) {
        lru.removeAll { $0 == path }
        lru.append(path)
        while lru.count > limit {
            let oldest = lru.removeFirst()
            images[oldest] = nil
            stamps[oldest] = nil
        }
    }
}
