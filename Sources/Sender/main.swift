// Menu bar app on the Mac you work on. Finds Retarget receivers on the
// Thunderbolt Bridge with Bonjour, connects to one, adds a virtual 5K display
// while connected and streams it, uncompressed 4:2:0, to the receiver.
//
//   retarget-sender [--synthetic]
//
// --synthetic streams generated full-screen changes, the worst case, for
// measuring the receiver.

import AppKit
import AppSupport
import CoreGraphics
import dnssd
import Updates
import Wire

let log = makeLog(category: "sender")

@MainActor
final class SenderApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let screen: ScreenSource
    private let screensAwake = ScreensAwake()
    private var statusItem: NSStatusItem?
    private let statusLine = NSMenuItem()
    private var linkMonitor: LinkMonitor?
    /// Looks for receivers while the Thunderbolt Bridge has a link.
    private var browser: ReceiverBrowser?
    private var session: Session?
    private var autoConnect = true
    // What the status line shows, also while the menu is open.
    private var linked = false { didSet { statusLine.title = status } }
    private var receivers: [String: FoundReceiver] = [:] { didSet { statusLine.title = status } }
    /// How the session is doing, or how the last one ended.
    private var sessionStatus = "" { didSet { statusLine.title = status } }
    /// macOS answers for the whole run of the app, so it is read at launch;
    /// after the user allows it, macOS offers to quit and reopen the app.
    /// A capture refused later (allowed, then taken back) sets it again.
    private var screenRecording: PermissionState = CGPreflightScreenCaptureAccess() ? .allowed : .missing {
        didSet { statusLine.title = status }
    }
    /// No way to ask: known from what Bonjour says while browsing.
    private var localNetwork = PermissionState.unknown
    private let updates = Updates()
    private let microphone = Microphone()
    /// Newer receiver versions this run has already checked for updates for.
    private var checkedForNewerThan: Set<String> = []
    private lazy var setup = SetupWindow(title: String(localized: "Retarget Setup"), permissions: [
        Permission(name: String(localized: "Screen Recording"),
                   purpose: String(localized: "To show this Mac's screen on the other Mac."),
                   pane: SettingsPane.screenRecording,
                   ask: requestScreenRecording,
                   note: String(localized: "After allowing it, choose Quit & Reopen when macOS offers it.")) { [unowned self] in
            screenRecording
        },
        Permission(name: String(localized: "Accessibility"),
                   purpose: String(localized: "To use this Mac with the other Mac's keyboard and mouse."),
                   pane: SettingsPane.accessibility, ask: { listInAccessibility(); return false }) {
            CGPreflightPostEventAccess() ? .allowed : .missing
        },
        Permission(name: String(localized: "Local Network"),
                   purpose: String(localized: "To find the other Mac over the Thunderbolt cable. Known once the cable is connected."),
                   pane: SettingsPane.privacyAndSecurity,
                   note: String(localized: "In Privacy & Security, choose Local Network and turn on Retarget.")) { [unowned self] in
            localNetwork
        },
    ] + [microphone.permission].compactMap { $0 })

    init(screen: ScreenSource) {
        self.screen = screen
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        log(appVersionLine())
        updates.changed = { [unowned self] in log("update waiting: \(updates.pending ?? "none")") }
        microphone.wantedChanged = { [unowned self] in session?.setMicrophoneWanted($0) }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = statusIcon()
        let menu = NSMenu()
        menu.delegate = self
        // menuNeedsUpdate sets each item's isEnabled; left on, AppKit would
        // enable every item with a target and action, Connect included.
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item

        // The receiving Mac stays awake while this one's screens are.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) {
            [screensAwake] _ in
            log("screens asleep")
            screensAwake.value = false
        }
        workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
            [screensAwake] _ in
            log("screens awake")
            screensAwake.value = true
        }

        if !setup.missing.isEmpty { log("not allowed yet: \(setup.missing.joined(separator: ", "))") }
        setup.showIfMissing()
        linkMonitor = LinkMonitor(interface: Wire.bridgeInterface) { [weak self] up in
            MainActor.assumeIsolated { self?.linkChanged(up: up) }
        }
        if linkMonitor == nil { log("cannot watch the Thunderbolt link; looking for a receiver anyway") }
        linkChanged(up: linkMonitor?.isUp ?? true)
    }

    /// Opened again while running, e.g. by a double-click: there is no other
    /// window to show that it runs.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        setup.show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        microphone.shutDown()
        session?.stop()
    }

    // MARK: Receivers and the session

    /// A link lost while this Mac's screens are awake means the cable was
    /// pulled: disconnect like an unplugged monitor, as TCP alone took 21
    /// seconds to give up, with windows out of reach on the virtual display.
    /// While they are asleep the receiving Mac may sleep too, which also
    /// drops the link; the session waits, so windows stay where they are.
    private func linkChanged(up: Bool) {
        guard up != linked else { return }
        log("Thunderbolt link \(up ? "up" : "down")")
        linked = up
        receivers = [:]
        browser = nil
        guard up else {
            if screensAwake.value { session?.stop() }
            return
        }
        browse()
    }

    private func browse() {
        browser = ReceiverBrowser(interface: Wire.bridgeInterface,
                                  found: { [weak self] in self?.found($0) },
                                  lost: { [weak self] in self?.lost($0) },
                                  failed: { [weak self] in self?.browseFailed($0) },
                                  trace: { log("bonjour: \($0)") })
        if browser == nil { log("cannot look for receivers on \(Wire.bridgeInterface)") }
    }

    /// macOS may refuse before the user has answered its Local Network
    /// prompt, so keep looking: the next browse after a yes succeeds.
    private func browseFailed(_ error: DNSServiceErrorType) {
        guard error == kDNSServiceErr_PolicyDenied else { return }
        if localNetwork != .missing {
            log("Local Network access is not allowed")
            localNetwork = .missing
            setup.show()
        }
        browser = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, linked, browser == nil else { return }
            browse()
        }
    }

    private func found(_ receiver: FoundReceiver) {
        localNetwork = .allowed
        log("found \(receiver.name) at \(receiver.host):\(receiver.port)")
        receivers[receiver.name] = receiver
        if !receiver.info.isCompatible {
            log("\(receiver.name) runs Retarget Receiver \(receiver.info.version ?? "?"), protocols \(receiver.info.accepts ?? [])")
            // This Mac is the older one: look for the update now, without a
            // window (no stream runs meanwhile, so none is needed either).
            if versionOrder(of: receiver) == .orderedDescending, let theirs = receiver.info.version,
               checkedForNewerThan.insert(theirs).inserted {
                updates.checkInBackground()
            }
        }
        connectIfIdle()
    }

    /// How `receiver`'s version compares with this app's; nil when either is unknown.
    private func versionOrder(of receiver: FoundReceiver) -> ComparisonResult? {
        guard let theirs = receiver.info.version, let ours = appVersion else { return nil }
        return theirs.compare(ours, options: .numeric)  // x.y: "1.9" < "1.10"
    }

    /// The receiver to connect to: the first by name this Mac can talk to,
    /// once it may record the screen. The only place that chooses one.
    private var nextReceiver: FoundReceiver? {
        guard screenRecording == .allowed || screen.isSynthetic else { return nil }
        return receivers.values.filter(\.info.isCompatible).min { $0.name < $1.name }
    }

    private func lost(_ name: String) {
        log("lost \(name)")
        receivers[name] = nil
        // A live session notices on its own when its receiver goes away.
    }

    private func connectIfIdle() {
        guard autoConnect, session == nil, let target = nextReceiver else { return }
        sessionStatus = String(localized: "Connecting to \(target.name)…")
        session = Session(target: target, screen: screen, screensAwake: screensAwake,
                          sound: microphone.sound) { [weak self] event in
            DispatchQueue.main.async { self?.handle(event, from: target) }
        }
    }

    private func handle(_ event: Session.Event, from target: FoundReceiver) {
        guard session?.target == target else { return }  // from a session already replaced
        switch event {
        case .connected:
            microphone.isConnected = true
        case .streaming(let fps):
            sessionStatus = String(localized: "Streaming to \(target.name) · \(fps, specifier: "%.0f") fps")
        case .ended(let captureDenied):
            session = nil
            microphone.isConnected = false
            sessionStatus = String(localized: "Not connected to \(target.name). Trying again…")  // why is in the log
            if captureDenied {
                screenRecording = .missing  // connecting again would only add and remove the display
                setup.show()
            }
            // Retry while the receiver is still advertised.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.connectIfIdle() }
        }
    }

    // MARK: Menu

    private var status: String {
        if screenRecording == .missing && !screen.isSynthetic { return String(localized: "Allow Screen Recording: choose Setup…") }
        if session != nil && autoConnect { return sessionStatus }
        if !linked { return String(localized: "No Thunderbolt connection. Check the cable.") }
        if !autoConnect { return String(localized: "Disconnected") }
        if receivers.isEmpty { return String(localized: "Looking for a receiver… Open Retarget Receiver on the other Mac.") }
        if nextReceiver == nil, let other = receivers.values.min(by: { $0.name < $1.name }) {
            return versionMismatch(other)
        }
        return sessionStatus  // about to connect again
    }

    /// Why this Mac does not connect to `receiver`, and which Mac to update.
    private func versionMismatch(_ receiver: FoundReceiver) -> String {
        let name = receiver.name
        guard let theirs = receiver.info.version, let order = versionOrder(of: receiver), order != .orderedSame else {
            return String(localized: "\"\(name)\" runs a different version of Retarget Receiver")
        }
        if order == .orderedAscending {
            return String(localized: "Update Retarget Receiver on \"\(name)\" (\(theirs)): right-click it in the Dock there")
        }
        return String(localized: "\"\(name)\" has a newer Retarget Receiver (\(theirs)): choose \(updates.menuTitle) below")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        statusLine.title = status
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        if session != nil {
            menu.addItem(withTitle: String(localized: "Disconnect"), action: #selector(disconnect), keyEquivalent: "").target = self
        } else {
            let connect = menu.addItem(withTitle: String(localized: "Connect"), action: #selector(connect), keyEquivalent: "")
            connect.target = self
            connect.isEnabled = nextReceiver != nil
        }
        menu.addItem(.separator())
        let missing = setup.missing
        if !missing.isEmpty {
            let names = missing.formatted(.list(type: .and, width: .narrow))
            let line = menu.addItem(withTitle: String(localized: "Not allowed yet: \(names)"),
                                    action: nil, keyEquivalent: "")
            line.isEnabled = false
        }
        menu.addItem(withTitle: String(localized: "Setup…"), action: #selector(showSetup), keyEquivalent: "").target = self
        menu.addItem(LoginItem.menuItem())
        for item in microphone.menuItems() { menu.addItem(item) }
        if updates.isAvailable { menu.addItem(updates.menuItem()) }
        menu.addItem(withTitle: String(localized: "Quit Retarget"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func connect() {
        autoConnect = true
        connectIfIdle()
    }

    @objc private func showSetup() {
        setup.show()
    }

    @objc private func disconnect() {
        autoConnect = false
        session?.stop()
    }
}

// MARK: - Main

let screen: ScreenSource = CommandLine.arguments.contains("--synthetic") ? .synthetic : .virtualDisplay

let app = NSApplication.shared
let delegate = SenderApp(screen: screen)
app.delegate = delegate
app.setActivationPolicy(.accessory)  // menu bar only, also when run outside the bundle
app.run()
