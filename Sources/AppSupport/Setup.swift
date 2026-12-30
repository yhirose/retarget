import AppKit

/// Whether the app has one of the things only the user can allow.
public enum PermissionState: Sendable {
    case allowed, missing
    /// Not known yet, e.g. Local Network before anything was looked up.
    case unknown
    /// Not set up, and the app works without it.
    case optional
}

/// One thing the app needs that only the user can allow, in System Settings.
@MainActor
public struct Permission {
    public let name: String
    /// What it is for, in one line.
    public let purpose: String
    /// Where it is allowed; nil when `ask` does it all.
    public let pane: URL?
    /// What the button says.
    public let button: String
    /// The state now. Called every second while the setup window is up.
    public let state: @MainActor () -> PermissionState
    /// Run by the button before it opens the pane, e.g. to put the app in the
    /// pane's list. Returns true when that was all there is to do (macOS put
    /// up its own dialog, or the app did it itself): the pane is then not opened.
    public let ask: (@MainActor () -> Bool)?
    /// Shown under the row while it is missing or optional.
    public let note: String?

    public init(name: String, purpose: String, pane: URL?, button: String = String(localized: "Open System Settings"),
                ask: (@MainActor () -> Bool)? = nil, note: String? = nil,
                state: @escaping @MainActor () -> PermissionState) {
        self.name = name
        self.purpose = purpose
        self.pane = pane
        self.button = button
        self.ask = ask
        self.note = note
        self.state = state
    }
}

/// The System Settings panes the apps send the user to. Local Network has
/// no anchor of its own (none in macOS 15's list of them), and Firewall's
/// only scrolls Network to it, so their rows say where to go from there.
public enum SettingsPane {
    private static let privacy = "x-apple.systempreferences:com.apple.preference.security"
    public static let accessibility = URL(string: privacy + "?Privacy_Accessibility")!
    public static let screenRecording = URL(string: privacy + "?Privacy_ScreenCapture")!
    public static let microphone = URL(string: privacy + "?Privacy_Microphone")!
    public static let privacyAndSecurity = URL(string: privacy)!
    public static let firewall = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")!
}

/// A window listing what the app needs, whether it has it, and a button to
/// the System Settings pane for each. macOS lets no app grant itself these,
/// so the window's job is to make the user's part one click per row. While
/// it is up it checks again every second, and once everything that was
/// missing is allowed it closes itself.
@MainActor
public final class SetupWindow: NSObject, NSWindowDelegate {
    private let title: String
    private let floating: Bool
    private let permissions: [Permission]
    private var window: NSWindow?
    private var marks: [NSTextField] = []
    private var buttons: [NSButton] = []
    private var notes: [NSTextField] = []
    private var timer: Timer?
    /// Something was missing while the window was up.
    private var sawMissing = false
    /// After the window closed, whether by the user or on its own.
    public var onClose: (() -> Void)?

    /// `floating`: above the app's full-screen window, which a click would
    /// otherwise bring over it; it then hides while the app is not in front.
    public init(title: String, floating: Bool = false, permissions: [Permission]) {
        self.title = title
        self.floating = floating
        self.permissions = permissions
    }

    /// Shown and not closed, also while hidden with the app.
    public private(set) var isOpen = false
    private var isVisible: Bool { window?.isVisible ?? false }

    /// Whether `window` is this setup window.
    public func owns(_ window: NSWindow) -> Bool { window === self.window }

    /// The names of what is missing now.
    public var missing: [String] { permissions.filter { $0.state() == .missing }.map(\.name) }

    public func showIfMissing() {
        if !missing.isEmpty { show() }
    }

    public func show() {
        if isOpen { return bringToFront() }
        isOpen = true
        let window = self.window ?? makeWindow()
        self.window = window
        refresh()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isVisible else { return }  // not while the app is hidden
                    self.refresh()
                }
            }
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)  // a menu bar app is not in front otherwise
    }

    /// Above the app's other windows, e.g. after they were brought forward.
    public func bringToFront() {
        if isOpen { window?.makeKeyAndOrderFront(nil) }
    }

    public func close() {
        window?.close()  // windowWillClose does the rest
    }

    public func windowWillClose(_ notification: Notification) {
        isOpen = false
        timer?.invalidate()
        timer = nil
        sawMissing = false
        DispatchQueue.main.async { [weak self] in self?.onClose?() }  // once the window is gone
    }

    private func refresh() {
        var anyMissing = false
        for (i, permission) in permissions.enumerated() {
            let state = permission.state()
            switch state {
            case .allowed:
                marks[i].stringValue = "✓"
                marks[i].textColor = .systemGreen
            case .missing:
                marks[i].stringValue = "✗"
                marks[i].textColor = .systemRed
                anyMissing = true
            case .unknown:
                marks[i].stringValue = "?"
                marks[i].textColor = .secondaryLabelColor
            case .optional:
                marks[i].stringValue = "–"
                marks[i].textColor = .secondaryLabelColor
            }
            buttons[i].isHidden = state == .allowed
            notes[i].isHidden = !(state == .missing || state == .optional) || permission.note == nil
        }
        if anyMissing { sawMissing = true } else if sawMissing { close() }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        if floating {
            window.level = .floating
            window.hidesOnDeactivate = true
        }

        let intro = NSTextField(wrappingLabelWithString:
            String(localized: "What Retarget needs you to allow. This window updates as you do."))
        var rows: [NSView] = [intro]
        for (i, permission) in permissions.enumerated() {
            let mark = NSTextField(labelWithString: "")
            mark.font = .boldSystemFont(ofSize: 15)
            mark.alignment = .center
            mark.widthAnchor.constraint(equalToConstant: 18).isActive = true  // the same for ✓, ✗ and ?
            let name = NSTextField(labelWithString: permission.name)
            name.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            let purpose = NSTextField(wrappingLabelWithString: permission.purpose)
            purpose.textColor = .secondaryLabelColor
            let note = NSTextField(wrappingLabelWithString: permission.note ?? "")
            note.textColor = .systemOrange
            let text = NSStackView(views: [name, purpose, note])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 2
            let button = NSButton(title: permission.button, target: self, action: #selector(open(_:)))
            button.tag = i
            button.setContentHuggingPriority(.required, for: .horizontal)
            let row = NSStackView(views: [mark, text, button])
            row.alignment = .firstBaseline
            row.spacing = 10
            marks.append(mark)
            notes.append(note)
            buttons.append(button)
            rows.append(row)
        }
        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(done))
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [NSView(), done])  // the button on the right, as in macOS's dialogs
        footer.distribution = .fill
        rows.append(footer)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for row in rows.dropFirst() {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        stack.widthAnchor.constraint(equalToConstant: 520).isActive = true
        window.contentView = stack
        return window
    }

    @objc private func open(_ sender: NSButton) {
        let permission = permissions[sender.tag]
        if permission.ask?() == true { return }  // one guide at a time
        if let pane = permission.pane { NSWorkspace.shared.open(pane) }
    }

    @objc private func done() {
        close()
    }
}
