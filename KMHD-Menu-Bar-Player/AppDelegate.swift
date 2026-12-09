import Carbon.HIToolbox
import Cocoa
import MediaPlayer
import Network
import ServiceManagement
import UserNotifications

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let radio = RadioPlayer()
    private var tracks: [Track] = []
    private var playlistTimer: Timer?
    private var updateTimer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var networkWasDown = false
    private var wasPlaying = false
    private var sleepTimer: Timer?
    private var sleepEnds: Date?
    private var lastNotifiedTrack: Track?
    private lazy var hotKey = GlobalHotKey { [weak self] in self?.radio.toggle() }

    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private lazy var aboutController = AboutWindowController()

    private let menuWidth: CGFloat = 280

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened from the disk image or Downloads: offer to move into Applications first.
        if AppMover.moveToApplicationsIfNeeded() { return }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
        }

        radio.onStateChange = { [weak self] in self?.playbackChanged() }

        setupRemoteCommands()
        UNUserNotificationCenter.current().delegate = self
        if UserDefaults.standard.bool(forKey: "globalShortcut") { hotKey.register() }
        startNetworkMonitor()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)

        updateStatusBarIcon()
        updateNowPlayingInfo()
        refreshPlaylist()
        playlistTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshPlaylist()
        }

        // The app can stay open for weeks, so look again every few hours; it checks GitHub at most daily.
        UpdateChecker.shared.checkInBackgroundIfDue()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            UpdateChecker.shared.checkInBackgroundIfDue()
        }

        if UserDefaults.standard.bool(forKey: "playOnLaunch") { radio.play() }
    }

    // MARK: - Clicks

    /// Left-click plays or pauses and right-click (or Control-click) opens the menu,
    /// unless "Left-Click Opens Menu" swaps them.
    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let secondaryClick = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if secondaryClick != UserDefaults.standard.bool(forKey: "leftClickOpensMenu") {
            showMenu()
        } else {
            radio.toggle()
        }
    }

    @objc private func togglePlayback() {
        radio.toggle()
    }

    private func showMenu() {
        rebuildMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: - Menu

    private func rebuildMenu() {
        menu.removeAllItems()

        if let current = tracks.first {
            menu.addItem(nowPlayingItem(for: current))
        } else {
            let item = NSMenuItem(title: "KMHD Jazz Radio", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let playItem = NSMenuItem(title: radio.isPlaying ? "Pause" : "Play",
                                  action: #selector(togglePlayback), keyEquivalent: "")
        playItem.target = self
        menu.addItem(playItem)
        menu.addItem(volumeItem())

        let earlier = tracks.dropFirst().prefix(4)
        if !earlier.isEmpty {
            menu.addItem(.separator())
            menu.addItem(headerItem("Earlier"))
            for track in earlier {
                let item = NSMenuItem(title: track.shortDescription, action: #selector(openTrack(_:)), keyEquivalent: "")
                let title = NSMutableAttributedString(string: timeFormatter.string(from: track.start) + "  ", attributes: [
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                ])
                title.append(NSAttributedString(string: track.shortDescription, attributes: [.font: NSFont.menuFont(ofSize: 0)]))
                item.attributedTitle = title
                item.target = self
                item.representedObject = track
                item.toolTip = track.album.isEmpty ? nil : track.album
                menu.addItem(item)
            }
        }

        let playlistItem = NSMenuItem(title: "Full Playlist on KMHD.org", action: #selector(openPlaylist), keyEquivalent: "")
        playlistItem.target = self
        if earlier.isEmpty { menu.addItem(.separator()) }
        menu.addItem(playlistItem)

        menu.addItem(.separator())

        menu.addItem(settingsMenuItem())

        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Quit KMHD.menu",
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // MARK: - Settings menu

    /// Settings live in a submenu, so changing one is a click away and there's no window to close.
    private func settingsMenuItem() -> NSMenuItem {
        let defaults = UserDefaults.standard
        let useLogo = defaults.bool(forKey: "useCustomIcon")
        let submenu = NSMenu()

        submenu.addItem(headerItem("Menu Bar"))
        let radioIcon = NSMenuItem(title: "Radio Icon", action: #selector(chooseRadioIcon), keyEquivalent: "")
        radioIcon.image = StatusIcon.image(useLogo: false, playing: false)
        radioIcon.state = useLogo ? .off : .on
        let logoIcon = NSMenuItem(title: "KMHD Logo", action: #selector(chooseLogoIcon), keyEquivalent: "")
        logoIcon.image = StatusIcon.image(useLogo: true, playing: false)
        logoIcon.state = useLogo ? .on : .off
        let trackName = NSMenuItem(title: "Show Track Name While Playing", action: #selector(toggleTrackName), keyEquivalent: "")
        trackName.state = defaults.bool(forKey: "showTrackInMenuBar") ? .on : .off

        let swapClicks = NSMenuItem(title: "Left-Click Opens Menu", action: #selector(toggleSwapClicks), keyEquivalent: "")
        swapClicks.state = defaults.bool(forKey: "leftClickOpensMenu") ? .on : .off

        submenu.addItem(radioIcon)
        submenu.addItem(logoIcon)
        submenu.addItem(trackName)
        submenu.addItem(swapClicks)
        submenu.addItem(.separator())

        submenu.addItem(headerItem("Playback"))
        let shortcut = NSMenuItem(title: "Play/Pause from Anywhere with ⌥⌘K", action: #selector(toggleGlobalShortcut), keyEquivalent: "")
        shortcut.state = defaults.bool(forKey: "globalShortcut") ? .on : .off
        let notify = NSMenuItem(title: "Notify When the Track Changes", action: #selector(toggleTrackNotifications), keyEquivalent: "")
        notify.state = defaults.bool(forKey: "notifyTrackChanges") ? .on : .off
        submenu.addItem(shortcut)
        submenu.addItem(sleepTimerMenuItem())
        submenu.addItem(notify)
        submenu.addItem(trackLinkMenuItem())
        submenu.addItem(.separator())

        submenu.addItem(headerItem("General"))
        // Read from macOS each time, so it matches System Settings → Login Items.
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleOpenAtLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let playOnLaunch = NSMenuItem(title: "Start Playing When Opened", action: #selector(togglePlayOnLaunch), keyEquivalent: "")
        playOnLaunch.state = defaults.bool(forKey: "playOnLaunch") ? .on : .off
        submenu.addItem(login)
        submenu.addItem(playOnLaunch)
        submenu.addItem(.separator())

        submenu.addItem(headerItem("Updates"))
        submenu.addItem(updateMenuItem())
        let autoUpdate = NSMenuItem(title: "Check Automatically", action: #selector(toggleAutoUpdate), keyEquivalent: "")
        autoUpdate.state = UpdateChecker.shared.checksAutomatically ? .on : .off
        submenu.addItem(autoUpdate)
        submenu.addItem(.separator())

        let build = UpdateChecker.buildNumber
        let version = build.isEmpty ? UpdateChecker.currentVersion : "\(UpdateChecker.currentVersion) (build \(build))"
        let versionItem = NSMenuItem(title: "Version \(version)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        submenu.addItem(versionItem)
        submenu.addItem(NSMenuItem(title: "About KMHD.menu", action: #selector(showAboutWindow), keyEquivalent: ""))

        for item in submenu.items where item.action != nil { item.target = self }

        // An update waiting to install is the one thing worth flagging from the top level.
        let updateReady = UpdateChecker.shared.availableRelease != nil
        let item = NSMenuItem(title: updateReady ? "Settings — Update Available" : "Settings", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: updateReady ? "gearshape.fill" : "gearshape", accessibilityDescription: nil)
        item.submenu = submenu
        return item
    }

    /// Shows what the updater is doing, inside Settings → Updates.
    private func updateMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        item.target = self
        switch UpdateChecker.shared.state {
        case .available(let release):
            item.title = "Install Update \(release.version)…"
        case .checking:
            item.title = "Checking for Updates…"
            item.action = nil
        case .downloading(let release):
            item.title = "Downloading \(release.version)…"
            item.action = nil
        case .installing:
            item.title = "Installing Update…"
            item.action = nil
        default:
            break
        }
        return item
    }

    private func sleepTimerMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        let off = NSMenuItem(title: "Off", action: #selector(setSleepTimer(_:)), keyEquivalent: "")
        off.tag = 0
        off.state = sleepEnds == nil ? .on : .off
        submenu.addItem(off)
        submenu.addItem(.separator())
        for minutes in [15, 30, 60, 90] {
            let item = NSMenuItem(title: "\(minutes) Minutes", action: #selector(setSleepTimer(_:)), keyEquivalent: "")
            item.tag = minutes
            submenu.addItem(item)
        }
        for item in submenu.items { item.target = self }

        var title = "Sleep Timer"
        if let ends = sleepEnds {
            let left = max(1, Int(ceil(ends.timeIntervalSinceNow / 60)))
            title = "Sleep Timer: \(left) min left"
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private enum TrackLink: String, CaseIterable {
        case appleMusic, spotify, kmhd
        var title: String {
            switch self {
            case .appleMusic: return "Apple Music"
            case .spotify: return "Spotify"
            case .kmhd: return "KMHD.org Playlist"
            }
        }
        static var current: TrackLink {
            TrackLink(rawValue: UserDefaults.standard.string(forKey: "trackLink") ?? "") ?? .appleMusic
        }
    }

    private func trackLinkMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        for link in TrackLink.allCases {
            let item = NSMenuItem(title: link.title, action: #selector(chooseTrackLink(_:)), keyEquivalent: "")
            item.representedObject = link.rawValue
            item.state = link == TrackLink.current ? .on : .off
            item.target = self
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Open Earlier Tracks In", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setSleepTimer(_ sender: NSMenuItem) {
        clearSleepTimer()
        guard sender.tag > 0 else { return }
        let seconds = TimeInterval(sender.tag * 60)
        sleepEnds = Date().addingTimeInterval(seconds)
        sleepTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.radio.stop()
            self?.clearSleepTimer()
        }
        // Setting a sleep timer means you want to listen until then.
        radio.play()
    }

    private func clearSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepEnds = nil
    }

    @objc private func chooseTrackLink(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.representedObject as? String, forKey: "trackLink")
    }

    @objc private func openTrack(_ sender: NSMenuItem) {
        guard let track = sender.representedObject as? Track else { return openPlaylist() }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let term = [track.title, track.artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard let query = term.addingPercentEncoding(withAllowedCharacters: allowed) else { return openPlaylist() }

        switch TrackLink.current {
        case .appleMusic:
            // Opens the Music app; the web page is the fallback.
            if let url = URL(string: "music://music.apple.com/search?term=\(query)"), NSWorkspace.shared.open(url) { return }
            NSWorkspace.shared.open(URL(string: "https://music.apple.com/search?term=\(query)")!)
        case .spotify:
            if let url = URL(string: "spotify:search:\(query)"),
               NSWorkspace.shared.urlForApplication(toOpen: url) != nil, NSWorkspace.shared.open(url) { return }
            NSWorkspace.shared.open(URL(string: "https://open.spotify.com/search/\(query)")!)
        case .kmhd:
            openPlaylist()
        }
    }

    @objc private func toggleSwapClicks() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: "leftClickOpensMenu"), forKey: "leftClickOpensMenu")
        updateStatusBarIcon()
    }

    @objc private func togglePlayOnLaunch() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: "playOnLaunch"), forKey: "playOnLaunch")
    }

    @objc private func toggleGlobalShortcut() {
        let defaults = UserDefaults.standard
        let on = !defaults.bool(forKey: "globalShortcut")
        defaults.set(on, forKey: "globalShortcut")
        if on {
            if !hotKey.register() {
                defaults.set(false, forKey: "globalShortcut")
                showWarning("⌥⌘K is already taken", "Another app is using ⌥⌘K, so KMHD.menu can't use it.")
            }
        } else {
            hotKey.unregister()
        }
    }

    @objc private func toggleTrackNotifications() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "notifyTrackChanges") {
            defaults.set(false, forKey: "notifyTrackChanges")
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            DispatchQueue.main.async {
                defaults.set(granted, forKey: "notifyTrackChanges")
                if granted {
                    self.lastNotifiedTrack = self.tracks.first
                } else {
                    self.showWarning("Notifications are off for KMHD.menu",
                                     "Turn them on in System Settings → Notifications → KMHD.menu, then try again.")
                }
            }
        }
    }

    private func notifyIfTrackChanged() {
        guard UserDefaults.standard.bool(forKey: "notifyTrackChanges"), radio.isPlaying,
              let track = tracks.first, Date() < track.end.addingTimeInterval(120),
              track != lastNotifiedTrack else { return }
        lastNotifiedTrack = track
        let content = UNMutableNotificationContent()
        content.title = track.title
        content.body = [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
        // One notification at a time: each new track replaces the last.
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "now-playing", content: content, trigger: nil))
    }

    /// Show banners even when the menu has just been used and the app counts as active.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    private func showWarning(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func chooseRadioIcon() {
        UserDefaults.standard.set(false, forKey: "useCustomIcon")
        updateStatusBarIcon()
    }

    @objc private func chooseLogoIcon() {
        UserDefaults.standard.set(true, forKey: "useCustomIcon")
        updateStatusBarIcon()
    }

    @objc private func toggleTrackName() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: "showTrackInMenuBar"), forKey: "showTrackInMenuBar")
        updateStatusBarIcon()
    }

    @objc private func toggleAutoUpdate() {
        let checker = UpdateChecker.shared
        checker.checksAutomatically.toggle()
        if checker.checksAutomatically { checker.checkInBackgroundIfDue() }
    }

    @objc private func toggleOpenAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at Login"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func nowPlayingItem(for track: Track) -> NSMenuItem {
        // The feed can lag a little, so only call it "now" until shortly after it should have ended.
        let isCurrent = Date() < track.end.addingTimeInterval(120)

        let label = NSTextField(labelWithString: isCurrent ? "Now playing" : "Last played")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor

        let title = NSTextField(labelWithString: track.title)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        let details = [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
        let detail = NSTextField(labelWithString: details)
        detail.font = .systemFont(ofSize: NSFont.systemFontSize)
        detail.textColor = .secondaryLabelColor

        for field in [label, title, detail] {
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        let stack = NSStackView(views: details.isEmpty ? [label, title] : [label, title, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 6, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 60))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        container.setFrameSize(NSSize(width: menuWidth, height: ceil(stack.fittingSize.height)))

        let item = NSMenuItem()
        item.view = container
        return item
    }

    private func volumeItem() -> NSMenuItem {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 28))

        let icon = NSImageView(frame: NSRect(x: 14, y: 6, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: "Volume")
        icon.contentTintColor = .secondaryLabelColor
        container.addSubview(icon)

        let slider = NSSlider(value: Double(radio.volume), minValue: 0, maxValue: 1,
                              target: self, action: #selector(volumeChanged(_:)))
        slider.frame = NSRect(x: 38, y: 4, width: menuWidth - 38 - 14, height: 20)
        slider.isContinuous = true
        container.addSubview(slider)

        let item = NSMenuItem()
        item.view = container
        return item
    }

    private func headerItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        item.isEnabled = false
        return item
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        radio.volume = Float(sender.doubleValue)
    }

    // MARK: - Playlist

    private func refreshPlaylist() {
        Playlist.fetchRecent { [weak self] fetched in
            guard let self = self, !fetched.isEmpty, fetched != self.tracks else { return }
            self.tracks = fetched
            self.updateStatusTitle()
            self.updateNowPlayingInfo()
            self.notifyIfTrackChanged()
        }
    }

    // MARK: - Playback state

    private func playbackChanged() {
        updateStatusBarIcon()
        updateNowPlayingInfo()
        // Buffering changes call this often; only fetch when playback actually starts.
        if radio.isPlaying && !wasPlaying {
            // Don't announce the track that was already on when you pressed play.
            lastNotifiedTrack = tracks.first
            refreshPlaylist()
        }
        // Stopping by hand cancels the sleep timer.
        if !radio.isPlaying { clearSleepTimer() }
        wasPlaying = radio.isPlaying
    }

    func updateStatusBarIcon() {
        guard let button = statusItem.button else { return }
        let useLogo = UserDefaults.standard.bool(forKey: "useCustomIcon")
        button.image = StatusIcon.image(useLogo: useLogo, playing: radio.isPlaying)
        button.alphaValue = radio.isBuffering ? 0.5 : 1.0
        let click = UserDefaults.standard.bool(forKey: "leftClickOpensMenu") ? "Right-click" : "Click"
        button.toolTip = radio.isPlaying ? "\(click) to pause KMHD" : "\(click) to play KMHD"
        updateStatusTitle()
    }

    private func updateStatusTitle() {
        guard let button = statusItem.button else { return }
        let showTrack = UserDefaults.standard.bool(forKey: "showTrackInMenuBar")
        guard showTrack, radio.isPlaying, let track = tracks.first,
              Date() < track.end.addingTimeInterval(120) else {
            button.title = ""
            return
        }
        var text = track.shortDescription
        if text.count > 32 { text = String(text.prefix(31)) + "…" }
        button.title = " " + text
    }

    // MARK: - Media keys and Control Center

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            self?.radio.play()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.radio.stop()
            return .success
        }
        center.stopCommand.addTarget { [weak self] _ in
            self?.radio.stop()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.radio.toggle()
            return .success
        }
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let track = tracks.first, Date() < track.end.addingTimeInterval(120) {
            info[MPMediaItemPropertyTitle] = track.title
            info[MPMediaItemPropertyArtist] = track.artist.isEmpty ? "KMHD Jazz Radio" : track.artist
            if !track.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = track.album }
        } else {
            info[MPMediaItemPropertyTitle] = "KMHD Jazz Radio"
        }
        center.nowPlayingInfo = info
        center.playbackState = radio.isPlaying ? .playing : .paused
    }

    // MARK: - Reconnect

    @objc private func didWake(_ notification: Notification) {
        // Give the network a moment to come back before restarting the stream.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.radio.reconnectIfNeeded()
            self?.refreshPlaylist()
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if path.status == .satisfied {
                    if self.networkWasDown {
                        self.networkWasDown = false
                        self.radio.reconnectIfNeeded()
                        self.refreshPlaylist()
                    }
                } else {
                    self.networkWasDown = true
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.tobybarnes.kmhd-menu-bar-player.network"))
        pathMonitor = monitor
    }

    // MARK: - Links and windows

    @objc private func openPlaylist() {
        NSWorkspace.shared.open(URL(string: "https://www.kmhd.org/playlist/")!)
    }

    @objc func showAboutWindow() {
        aboutController.show()
    }

    @objc func checkForUpdates() {
        let checker = UpdateChecker.shared
        if let release = checker.availableRelease {
            checker.install(release)
        } else {
            checker.check(interactive: true)
        }
    }

    // MARK: - Cleanup

    func applicationWillTerminate(_ notification: Notification) {
        pathMonitor?.cancel()
        playlistTimer?.invalidate()
        updateTimer?.invalidate()
        sleepTimer?.invalidate()
        hotKey.unregister()
    }
}

/// A system-wide ⌥⌘K that plays or pauses. Carbon hot keys need no Accessibility permission.
final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
    }

    /// Returns false when another app already holds the shortcut.
    @discardableResult
    func register() -> Bool {
        guard hotKeyRef == nil else { return true }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData = userData else { return noErr }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { hotKey.action() }
            return noErr
        }, 1, &eventType, context, &handlerRef)

        let id = EventHotKeyID(signature: OSType(0x4B4D_4844), id: 1) // "KMHD"
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_K), UInt32(cmdKey | optionKey), id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            unregister()
            return false
        }
        return true
    }

    func unregister() {
        if let hotKeyRef = hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef = handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
    }
}
