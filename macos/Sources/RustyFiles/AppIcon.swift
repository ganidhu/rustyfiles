import AppKit
import UniformTypeIdentifiers

/// Settings › Appearance › App icon (Windows' app_icon.rs): a picture of one's own for
/// rustyfiles in the Dock. The app's bundle is left as it is (changing it would break its
/// signature and be undone by the next update): the picture is copied to Application Support
/// and put on the Dock each time rustyfiles starts.
@MainActor
enum AppIcon {
    private static var file: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("rustyfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("app-icon")
    }

    private static let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")

    static var isCustom: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// Puts the chosen picture on the Dock, or the app's own icon back.
    static func apply() {
        NSApp.applicationIconImage = isCustom ? NSImage(contentsOf: file) : nil
    }

    static func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .icns]
        panel.message = String(localized: "Choose a picture for rustyfiles' icon in the Dock.")
        guard panel.runModal() == .OK, let u = panel.url, NSImage(contentsOf: u) != nil else { return }
        try? FileManager.default.removeItem(at: file)
        guard (try? FileManager.default.copyItem(at: u, to: file)) != nil else { return NSSound.beep() }
        applied()
    }

    /// Finder's own icon, as the system draws it, written at 1024 pixels for Retina Dock icons.
    static func useFinder() {
        let icon = NSWorkspace.shared.icon(forFile: finder.path)
        let px = 1024
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return NSSound.beep() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return NSSound.beep() }
        try? FileManager.default.removeItem(at: file)
        guard (try? png.write(to: file)) != nil else { return NSSound.beep() }
        applied()
    }

    static func reset() {
        try? FileManager.default.removeItem(at: file)
        applied()
    }

    private static func applied() {
        apply()
        NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "appIcon"])
    }
}
