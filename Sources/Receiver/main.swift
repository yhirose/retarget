// Shows a remote screen streamed by retarget-sender in a full-screen window
// and sends this Mac's keyboard and mouse back. Run it as the app bundle
// (scripts/build-apps.sh) so it gets a window session. It comes to the front
// when a sender connects and hides when it leaves. Hold Esc for a second to
// get this Mac back meanwhile; quit from the Dock.

import AppKit
import AppSupport
import AVFoundation
import dnssd
import IOKit.pwr_mgt
import QuartzCore
import Updates
import Wire

let log = makeLog(category: "receiver")

/// Bytes received between handing rows to the GPU: small enough that the
/// copies keep pace with the network, large enough to keep commits few.
let receiveChunk = 1 << 20

/// Keeps this Mac awake while the sending Mac is in use, as its own keyboard
/// would: every frame or keep-alive declares user activity (which also wakes
/// a dark display). Declaring activity does not reset the HID idle time, so
/// the screen saver would still start (and lock this Mac); holding off idle
/// display sleep alongside keeps it away, as video players do. Once frames
/// and keep-alives stop, because the sender's screens went to sleep or it
/// left, both are withdrawn and this Mac goes back to its own settings.
/// A screen saver that started meanwhile stays until this Mac's own keyboard
/// or mouse is touched: neither assertion stops it, nor do synthetic events
/// (tried on macOS 13).
final class ActivityKeeper: @unchecked Sendable {
    private let lock = NSLock()
    private var assertion: IOPMAssertionID = 0  // 0: none held
    private var displayAssertion: IOPMAssertionID = 0  // held exactly while `assertion` is
    private var lastDeclared: UInt64 = 0
    private var lastSeen: UInt64 = 0
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))

    /// Silence for this long means the sender's screens are asleep: three
    /// keep-alives missed.
    private static let silence = Wire.keepAliveInterval * 3

    init() {
        timer.schedule(deadline: .now() + Wire.keepAliveInterval, repeating: Wire.keepAliveInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            lock.lock(); defer { lock.unlock() }
            if assertion != 0 && Double(now() - lastSeen) / 1e9 >= Self.silence { withdraw() }
        }
        timer.resume()
    }

    /// A frame or keep-alive arrived.
    func sawSender() {
        lock.lock(); defer { lock.unlock() }
        lastSeen = now()
        guard assertion == 0 || Double(lastSeen - lastDeclared) / 1e9 >= Wire.keepAliveInterval / 2 else { return }
        lastDeclared = lastSeen
        let reason = "Retarget: the sending Mac is in use" as CFString
        if assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &displayAssertion)
        }
        IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &assertion)
    }

    /// The sender left.
    func senderLeft() {
        lock.lock(); defer { lock.unlock() }
        withdraw()
    }

    private func withdraw() {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion)
        assertion = 0
        if displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = 0
        }
        log("sender silent: this Mac may sleep again")
    }
}

/// The connection being served, dropped when the Thunderbolt cable is pulled:
/// TCP alone took 55 seconds to give up, with this Mac's screen and input
/// taken all the while.
final class LiveConnection: @unchecked Sendable {
    /// Away from the main queue: sending input from there may be what is
    /// stuck on the dead connection.
    private let queue = DispatchQueue(label: "link", qos: .userInitiated)
    private var linkMonitor: LinkMonitor?
    private var pendingDrop: DispatchWorkItem?  // only used on `queue`
    private let lock = NSLock()
    private var fd: Int32 = -1

    /// The link is also lost while this Mac sleeps, and was back within 0.9
    /// seconds of waking each time; the connection survives that.
    private static let grace: TimeInterval = 2

    init() {
        linkMonitor = LinkMonitor(interface: Wire.bridgeInterface, queue: queue) { [weak self] in
            self?.linkChanged(up: $0)
        }
        if linkMonitor == nil { log("cannot watch the Thunderbolt link") }
    }

    func begin(_ fd: Int32) {
        lock.lock(); defer { lock.unlock() }
        self.fd = fd
    }

    /// Before the socket is closed, so drop() cannot hit a reused descriptor.
    func end() {
        lock.lock(); defer { lock.unlock() }
        fd = -1
    }

    private func linkChanged(up: Bool) {
        if up {
            pendingDrop?.cancel()
            pendingDrop = nil
        } else if pendingDrop == nil {  // the same state may be reported again
            let item = DispatchWorkItem { [weak self] in self?.drop() }
            pendingDrop = item
            queue.asyncAfter(deadline: .now() + Self.grace, execute: item)
        }
    }

    /// Fails every read and write on the connection, blocked ones included;
    /// serve() then cleans up.
    private func drop() {
        pendingDrop = nil
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        log("Thunderbolt link down: dropping the sender")
        shutdown(fd, SHUT_RDWR)
    }
}

func serve(listener: Int32, renderer: Renderer, outbox: Outbox, connection: LiveConnection,
           microphone: Microphone) {
    let activity = ActivityKeeper()
    while true {
        var fd: Int32 = -1
        do {
            // Only the Thunderbolt Bridge: anyone on the same Wi-Fi could
            // otherwise take this screen and read what is typed here.
            fd = try tcpAccept(listener, onlyOver: Wire.bridgeInterface) {
                log("refused a connection that did not come over the Thunderbolt Bridge")
            }
            connection.begin(fd)
            log("sender connected")
            guard let (width, height) = try receiveHello(fd) else { throw WireError(message: "closed before hello") }
            log("remote screen \(width)x\(height)")
            renderer.configure(width: width, height: height)
            outbox.attach(fd, remoteSize: CGSize(width: width, height: height))
            DispatchQueue.main.async { showScreen() }
            // wait: for a frame to start; receive: the rest of it, with the
            // GPU copying rows meanwhile; draw: encode and present.
            var stats = PhaseStats("wait", "receive", "draw")
            var idleSince = now()
            var hasPicture = false  // until then the textures hold nothing to show
            while true {
                guard let header = try receiveFrameHeader(fd) else { break }
                activity.sawSender()
                microphone.setWanted(header.wantsMicrophone)
                if header.isKeepAlive {
                    try outbox.send([Wire.ackType])
                    // Nothing new, but what was drawn last may never have
                    // reached the screen: a still picture would stay black
                    // after unlocking.
                    if hasPicture { renderer.redrawIfLost() }
                    continue
                }
                let start = now()  // the frame has started to arrive
                let payload = renderer.beginFrame(header)
                var got = 0
                while got < header.payloadBytes {
                    let n = min(receiveChunk, header.payloadBytes - got)
                    guard try recvAll(fd, payload + got, n) else { throw WireError(message: "closed mid-frame") }
                    got += n
                    renderer.received(got)
                }
                try outbox.send([Wire.ackType])  // let the sender prepare the next frame meanwhile
                let received = now()
                renderer.draw()
                hasPicture = true
                let drawn = now()
                if let (_, summary) = stats.add(bytes: header.payloadBytes, start - idleSince, received - start,
                                                drawn - received) {
                    log("\(summary)  \(renderer.takePresentDelays())")
                }
                idleSince = drawn
            }
            log("sender disconnected")
        } catch {
            log("connection lost: \(error)")
        }
        activity.senderLeft()
        microphone.setWanted(false)
        outbox.detach()
        connection.end()
        if fd >= 0 { close(fd) }
        renderer.clear()
        DispatchQueue.main.async { hideScreen() }
    }
}

/// A sender connected: take over this Mac's screen and input, as a monitor
/// shows its input once a signal arrives.
@MainActor func showScreen() {
    (NSApp.delegate as? AppDelegate)?.senderConnected()
}

/// No sender: give this Mac its own screen back.
@MainActor func hideScreen() {
    NSApp.hide(nil)
}

/// Everything written to the sender: acks from the network thread, input
/// events from the main thread and sound from the recording's, serialized so
/// messages never interleave.
final class Outbox: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var size = CGSize.zero

    func attach(_ fd: Int32, remoteSize: CGSize) {
        lock.lock(); defer { lock.unlock() }
        self.fd = fd
        size = remoteSize
    }

    /// Before the socket is closed, so nothing writes to a reused descriptor.
    func detach() {
        lock.lock(); defer { lock.unlock() }
        fd = -1
    }

    /// The remote screen's size in pixels, zero while nobody is connected.
    var remoteSize: CGSize {
        lock.lock(); defer { lock.unlock() }
        return fd >= 0 ? size : .zero
    }

    func send(_ bytes: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        try bytes.withUnsafeBytes { try sendAll(fd, $0.baseAddress!, $0.count) }
    }
}

/// Borderless windows refuse key status unless told otherwise.
final class ScreenWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var input: InputForwarder?
    private var outbox: Outbox?
    private var advertiser: ServiceAdvertiser?
    private var cursorHidden = false
    /// Advertising needs Local Network access from macOS 15 on.
    private var localNetwork = PermissionState.unknown
    /// Read off the main thread: what the last check found.
    private var firewall = PermissionState.unknown
    private var checkingFirewall = false
    private let updates = Updates()
    private var microphone: Microphone?
    private var askingForMicrophone = false
    private lazy var setup: SetupWindow = {
        var permissions = [
            Permission(name: String(localized: "Accessibility"),
                       purpose: String(localized: "To use the other Mac with this Mac's keyboard and mouse."),
                       pane: SettingsPane.accessibility,
                       ask: { listInAccessibility(events: InputForwarder.tapEvents); return false }) {
                AXIsProcessTrusted() ? .allowed : .missing
            },
            Permission(name: String(localized: "Firewall"),
                       purpose: String(localized: "To let the other Mac connect. Missing only if the firewall blocks Retarget Receiver."),
                       pane: SettingsPane.firewall,
                       note: String(localized: "Choose Firewall, then Options, and set Retarget Receiver to allow connections.")) {
                [unowned self] in
                checkFirewall()
                return firewall
            },
            Permission(name: String(localized: "Microphone (optional)"),
                       purpose: String(localized: "So that apps on the other Mac can use this Mac's microphone."),
                       pane: SettingsPane.microphone,
                       ask: { [unowned self] in askForMicrophone() }) {
                Microphone.permission
            },
        ]
        if #available(macOS 15, *) {
            permissions.append(Permission(name: String(localized: "Local Network"),
                                          purpose: String(localized: "So the other Mac can find this one."),
                                          pane: SettingsPane.privacyAndSecurity,
                                          note: String(localized: "In Privacy & Security, choose Local Network and turn on Retarget Receiver.")) { [unowned self] in localNetwork })
        }
        let setup = SetupWindow(title: String(localized: "Retarget Receiver Setup"), floating: true, permissions: permissions)
        setup.onClose = { [unowned self] in backToStream() }
        return setup
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        log(appVersionLine())
        updates.changed = { [unowned self] in
            log("update waiting: \(updates.pending ?? "none")")
            NSApp.dockTile.badgeLabel = updates.pending == nil ? nil : "1"
        }
        // Back from Sparkle's window. A background check that ends while
        // this app is behind others, or while the stream is up, changes nothing.
        updates.sessionEnded = { [unowned self] in
            if NSApp.isActive { backToStream() }
        }
        // This Mac is mostly a display now, so be there after a restart.
        LoginItem.enableByDefault()
        guard let screen = NSScreen.main else { log("no screen"); exit(1) }
        let layer = CAMetalLayer()
        layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        layer.contentsScale = screen.backingScaleFactor
        layer.drawableSize = CGSize(width: screen.frame.width * screen.backingScaleFactor,
                                    height: screen.frame.height * screen.backingScaleFactor)
        let renderer: Renderer
        do {
            renderer = try Renderer(layer: layer)
        } catch {
            log("\(error)")
            exit(1)
        }
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layer = layer
        let window = ScreenWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.backgroundColor = .black
        self.window = window
        log("drawable \(Int(layer.drawableSize.width))x\(Int(layer.drawableSize.height))")

        let outbox = Outbox()
        self.outbox = outbox
        let notice = Self.makeNotice(in: view)
        let input = InputForwarder(outbox: outbox, window: window)
        input.blockedChanged = { notice.isHidden = !$0 }
        self.input = input
        do {
            let listener = try tcpListen(port: Wire.defaultPort)
            try advertise()
            log("listening on port \(Wire.defaultPort), advertised as \(Wire.serviceType)")
            let connection = LiveConnection()
            let microphone = Microphone(outbox: outbox)
            self.microphone = microphone
            Thread.detachNewThread {
                serve(listener: listener, renderer: renderer, outbox: outbox, connection: connection,
                      microphone: microphone)
            }
        } catch {
            log("\(error)")
            exit(1)
        }
        // The firewall's state is read in the background: decide once it is in.
        DispatchQueue.global(qos: .userInitiated).async {
            let firewall = Firewall.stateForThisApp()
            DispatchQueue.main.async { [self] in
                self.firewall = firewall
                let missing = setup.missing
                if missing.isEmpty {
                    NSApp.hide(nil)  // stay out of the way until a sender connects
                } else {
                    log("not allowed yet: \(missing.joined(separator: ", "))")
                    showSetup()
                }
            }
        }
    }

    /// Refreshes `firewall` in the background, one check at a time.
    private func checkFirewall() {
        guard !checkingFirewall else { return }
        checkingFirewall = true
        DispatchQueue.global(qos: .utility).async {
            let state = Firewall.stateForThisApp()
            DispatchQueue.main.async { [self] in
                firewall = state
                checkingFirewall = false
            }
        }
    }

    /// macOS 15 and later refuse it without Local Network access, maybe
    /// before the user has answered the prompt: then try again until allowed.
    private func advertise() throws {
        let info = ReceiverInfo(accepts: [Wire.protocolID], version: appVersion)
        advertiser = try ServiceAdvertiser(port: Wire.defaultPort, info: info) { [weak self] error in
            guard let self else { return }
            guard error == kDNSServiceErr_PolicyDenied else {
                if error == kDNSServiceErr_NoError { localNetwork = .allowed }
                return
            }
            if localNetwork != .missing {
                log("Local Network access is not allowed: cannot advertise")
                localNetwork = .missing
                showSetup()
            }
            advertiser = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, advertiser == nil else { return }
                do { try advertise() } catch { log("\(error)") }
            }
        }
    }

    private var senderIsConnected: Bool { (outbox?.remoteSize.width ?? 0) > 0 }

    /// macOS's own question about the microphone, the first time an app on the
    /// sender records or from the setup window, and whether it was put up: it
    /// is only while the user has not answered it. Until then this Mac has its
    /// pointer back; after a no, the setup window shows where to change it.
    @discardableResult
    func askForMicrophone() -> Bool {
        guard Microphone.isUndecided else { return false }
        guard !askingForMicrophone else { return true }
        askingForMicrophone = true
        giveBackInput()
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            log("microphone \(allowed ? "allowed" : "not allowed")")
            DispatchQueue.main.async { [self] in
                askingForMicrophone = false
                if allowed { microphone?.permissionGiven() }
                if allowed { cover() } else { showSetup() }
            }
        }
        return true
    }

    func senderConnected() {
        if !setup.missing.isEmpty { showSetup() }  // above the stream
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        cover()  // when it was in front already
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        cover()
    }

    /// In front: cover the whole screen and leave the pointer and the
    /// keyboard and mouse to the sender. With the setup window up the pointer
    /// stays here, and without a sender the screen is left as it is. Never
    /// over Sparkle's window: choosing "Update to x.y…" brings this app to the
    /// front, and the user must be able to click in that window.
    private func cover() {
        guard NSApp.isActive, !setup.isOpen || senderIsConnected, !updateWindowShown, !askingForMicrophone else { return }
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        window?.makeKeyAndOrderFront(nil)
        guard !setup.isOpen else { return setup.bringToFront() }
        if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }
        input?.capture()
    }

    /// One of Sparkle's windows (an update, "You're up to date", an error) is
    /// on screen: they are this app's only windows besides the stream and setup.
    private var updateWindowShown: Bool {
        NSApp.windows.contains { $0.isVisible && $0 !== window && !setup.owns($0) }
    }

    /// After the setup window or Sparkle's closes: the stream, or out of the
    /// way while no sender is connected. Not while the other one is still up:
    /// hiding the app would take it away too.
    private func backToStream() {
        guard !setup.isOpen, !updateWindowShown else { return }
        if senderIsConnected { cover() } else { NSApp.hide(nil) }
    }

    /// Shown over the stream while this Mac's keyboard and mouse cannot be
    /// taken, so the screen does not look as if they should work.
    private static func makeNotice(in view: NSView) -> NSView {
        let text = NSTextField(labelWithString: [
            String(localized: "This Mac's keyboard and mouse are not sent: allow Retarget Receiver in Accessibility."),
            String(localized: "Press Command-Tab, then right-click Retarget Receiver in the Dock and choose Setup…"),
        ].joined(separator: "\n"))
        text.font = .systemFont(ofSize: 16)
        text.textColor = .white
        text.alignment = .center
        text.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 0, alpha: 0.75).cgColor
        box.layer?.cornerRadius = 10
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(text)
        view.addSubview(box)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            text.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -20),
            text.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            text.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            box.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            box.topAnchor.constraint(equalTo: view.topAnchor, constant: 48),
        ])
        box.isHidden = true
        return box
    }

    /// The setup window takes the pointer and keyboard until it closes.
    private func showSetup() {
        giveBackInput()
        setup.show()
    }

    /// This Mac's own pointer, keyboard and mouse again.
    private func giveBackInput() {
        input?.release()
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
    }

    @objc private func showSetupFromMenu() {
        showSetup()
    }

    func applicationDidResignActive(_ notification: Notification) {
        giveBackInput()
    }

    /// Right-clicking the Dock icon: the receiver has no other menu.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Setup…"), action: #selector(showSetupFromMenu), keyEquivalent: "").target = self
        if updates.isAvailable { menu.addItem(updates.menuItem()) }
        menu.addItem(LoginItem.menuItem())
        return menu
    }

    /// Clicking the Dock icon while hidden brings the screen back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.unhide(nil)
        return true
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
