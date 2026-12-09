import Cocoa

/// Offers to move the app into Applications when it's opened from the disk image,
/// Downloads or anywhere else. From Applications it keeps running after the disk
/// image is ejected, can open at login and the updater can replace it in place.
enum AppMover {
    private static let declinedKey = "declinedMoveToApplications"

    /// Returns true when a copy in Applications is about to launch and this one should stop.
    static func moveToApplicationsIfNeeded() -> Bool {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let path = bundle.path
        let userApplications = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications").path

        if path.hasPrefix("/Applications/") || path.hasPrefix(userApplications + "/") { return false }

        let fromDiskImage = path.hasPrefix("/Volumes/")
        let translocated = path.contains("/AppTranslocation/")
        let temporary = fromDiskImage || translocated

        // A copy built with ./build.sh runs from the repo; leave it there.
        if !temporary && path.contains("/build/") { return false }
        if !temporary && UserDefaults.standard.bool(forKey: declinedKey) { return false }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Move KMHD.menu to Applications?"
        alert.informativeText = temporary
            ? "It's running from the download. In Applications it keeps playing after you eject the disk image, can open at login and updates itself."
            : "In Applications it can open at login and update itself."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        if !temporary {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
        }

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: declinedKey)
        }
        guard response == .alertFirstButtonReturn else { return false }

        do {
            let installed = try install(bundle, trashOriginal: !temporary)
            relaunch(installed, ejecting: fromDiskImage ? volumePath(for: bundle) : nil)
            return true
        } catch {
            let failure = NSAlert()
            failure.messageText = "Couldn't move KMHD.menu"
            failure.informativeText = "Drag KMHD.menu into your Applications folder, then open it from there.\n\n\(error.localizedDescription)"
            failure.alertStyle = .warning
            failure.runModal()
            return false
        }
    }

    // MARK: - Moving

    private static func install(_ bundle: URL, trashOriginal: Bool) throws -> URL {
        quitOtherCopies()

        let fm = FileManager.default
        var folder = URL(fileURLWithPath: "/Applications")
        if !fm.isWritableFile(atPath: folder.path) {
            // Without admin rights, ~/Applications works the same way.
            folder = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        let target = folder.appendingPathComponent(bundle.lastPathComponent)
        if fm.fileExists(atPath: target.path) {
            try fm.trashItem(at: target, resultingItemURL: nil)
        }
        try run("/usr/bin/ditto", [bundle.path, target.path])
        // The copy is the one the user already chose to open, so macOS doesn't need to ask again.
        try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", target.path])

        // Copies from before the rename to KMHD.menu would otherwise sit beside the new one.
        let oldName = folder.appendingPathComponent("KMHD-Menu-Bar-Player.app")
        if oldName.path != target.path,
           Bundle(url: oldName)?.bundleIdentifier == Bundle.main.bundleIdentifier {
            try? fm.trashItem(at: oldName, resultingItemURL: nil)
        }

        if trashOriginal {
            try? fm.trashItem(at: bundle, resultingItemURL: nil)
        }
        return target
    }

    /// Quits an older copy that's already running, such as the previous version in Applications.
    private static func quitOtherCopies() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0 != NSRunningApplication.current }
        guard !others.isEmpty else { return }

        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while others.contains(where: { !$0.isTerminated }) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    private static func volumePath(for bundle: URL) -> String? {
        let parts = bundle.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return nil }
        return "/Volumes/" + parts[2]
    }

    /// Waits for this copy to quit, ejects the disk image, then opens the installed copy.
    private static func relaunch(_ app: URL, ejecting volume: String?) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        if [ -n "$1" ]; then /usr/bin/hdiutil detach "$1" -quiet || true; fi
        /usr/bin/open "$0"
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script, app.path, volume ?? ""]
        try? task.run()
        NSApp.terminate(nil)
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw NSError(domain: "AppMover", code: Int(task.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "The copy into Applications didn't finish.",
            ])
        }
    }
}
