import AppKit

// `RustyFiles --state`: the running rustyfiles' open folders and selection as JSON, when allowed (StateAPI)
if CommandLine.arguments.dropFirst().first == "--state" { exit(StateAPI.cliMain()) }

// `RustyFiles --finder-watch`: the per-user Finder activation watcher (Settings › Advanced)
if CommandLine.arguments.dropFirst().first == "--finder-watch" {
    MainActor.assumeIsolated { FinderDockWatch.run() }
}

// Velopack's hooks, and an update downloaded before put in place, come first (rf-mac updates.rs)
updatesStartup()

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
