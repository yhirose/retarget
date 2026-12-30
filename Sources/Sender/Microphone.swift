import AppKit
import AppSupport
import CoreAudio
import IOKit.audio
import IOKit.pwr_mgt
import MicrophoneDriver
import Wire

/// The other Mac's microphone as one of this Mac's, through the driver in
/// Sources/MicrophoneDriver, for those who install it. Apps see it for as long
/// as the driver's hidden feed is played into; InputChoice says when that is,
/// and when it is the default microphone. While an app records from it, the
/// other Mac records, and the feed plays its sound instead of silence.
@MainActor
final class Microphone {
    /// Filled by the session, emptied by the feed.
    let sound = SoundBuffer()
    /// Called when isWanted changes, for the session to pass on.
    var wantedChanged: ((Bool) -> Void)?
    /// An app records from it and the other Mac can be heard.
    private var isWanted = false {
        didSet {
            guard isWanted != oldValue else { return }
            log("microphone \(isWanted ? "in use" : "not in use")")
            if isWanted { sound.reset() }
            wantedChanged?(isWanted)
        }
    }
    /// A session is up, so the other Mac can be heard.
    var isConnected = false {
        didSet { if isConnected != oldValue { update() } }
    }

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var feed: (device: AudioObjectID, proc: AudioDeviceIOProcID)?
    private var lidPort: IONotificationPortRef?
    private var lidNotification: io_object_t = 0
    private lazy var deviceChanged: AudioObjectPropertyListenerBlock = { @Sendable [weak self] _, _ in
        MainActor.assumeIsolated { self?.update() }
    }

    init() {
        allowIdleSleep()
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var property = address(selector)
            AudioObjectAddPropertyListenerBlock(system, &property, .main, deviceChanged)
        }
        // Core Audio started again: every listener and player on a device is gone.
        var restarted = address(kAudioHardwarePropertyServiceRestarted)
        AudioObjectAddPropertyListenerBlock(system, &restarted, .main) { @Sendable [weak self] _, _ in
            MainActor.assumeIsolated { self?.startOver() }
        }
        watchLid()
        update()
    }

    private func startOver() {
        log("Core Audio restarted")
        allowIdleSleep()
        stopFeed()
        device = AudioObjectID(kAudioObjectUnknown)
        update()
    }

    /// The feed may play silence for hours, and playing would keep this Mac
    /// awake. An app that records keeps it awake itself.
    private func allowIdleSleep() {
        var property = address(kAudioHardwarePropertySleepingIsAllowed), allowed: UInt32 = 1
        AudioObjectSetPropertyData(system, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allowed)
    }

    /// Before the app quits. The feed stops even if an app is still recording,
    /// which would otherwise keep it playing.
    func shutDown() {
        isConnected = false
        stopFeed()
    }

    /// Brings everything in line with what is there now.
    private func update() {
        let found = deviceID(uid: kRetargetMicrophoneUID)
        if found != device {
            device = found
            log("microphone \(found == kAudioObjectUnknown ? "no longer listed" : "listed")")
            if found != kAudioObjectUnknown {
                var property = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
                AudioObjectAddPropertyListenerBlock(found, &property, .main, deviceChanged)
            }
        }
        chooseInput()
        let inUse = device != kAudioObjectUnknown
            && value(device, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) != 0
        isWanted = inUse && isConnected
        if InputChoice.isOffered(lidClosed: isLidClosed(), connected: isConnected, inUse: inUse) {
            startFeed()
        } else {
            stopFeed()
        }
    }

    // MARK: The default microphone

    private func chooseInput() {
        guard device != kAudioObjectUnknown else { return }
        let current: AudioObjectID = value(system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectUnknown)
        let builtIn = builtInMicrophone()
        let choice: InputChoice = current == device ? .retarget : current == builtIn ? .builtIn : .other
        let wanted = InputChoice.wanted(current: choice, lidClosed: isLidClosed(), connected: isConnected)
        guard wanted != choice, var target = wanted == .retarget ? device : builtIn else { return }
        var property = address(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectSetPropertyData(system, &property, 0, nil, UInt32(MemoryLayout.size(ofValue: target)), &target)
        log("default microphone: \(wanted == .retarget ? "the other Mac's" : "this Mac's own") (\(status))")
    }

    private func builtInMicrophone() -> AudioObjectID? {
        // By its source: a headset in the headphone jack is a built-in device too.
        devices().first {
            value($0, kAudioDevicePropertyDataSource, UInt32(0), scope: kAudioObjectPropertyScopeInput)
                == UInt32(kIOAudioInputPortSubTypeInternalMicrophone)
        }
    }

    private func watchLid() {
        guard powerRoot != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        lidPort = port
        IOServiceAddInterestNotification(port, powerRoot, kIOGeneralInterest, { context, _, message, _ in
            // kIOPMMessageClamshellStateChange, a macro Swift does not import.
            guard message == 0xE003_4100 else { return }
            let microphone = Unmanaged<Microphone>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { microphone.update() }
        }, Unmanaged.passUnretained(self).toOpaque(), &lidNotification)
    }

    // MARK: Playing into the driver

    private func startFeed() {
        guard feed == nil else { return }
        let target = deviceID(uid: kRetargetFeedUID)
        guard target != kAudioObjectUnknown else { return }
        var proc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&proc, target, nil, playBlock(sound))
        guard status == noErr, let proc else { return log("cannot play into the microphone: \(status)") }
        status = AudioDeviceStart(target, proc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(target, proc)
            return log("cannot start playing into the microphone: \(status)")
        }
        feed = (target, proc)
    }

    private func stopFeed() {
        guard let feed else { return }
        AudioDeviceStop(feed.device, feed.proc)
        AudioDeviceDestroyIOProcID(feed.device, feed.proc)
        self.feed = nil
    }

    // MARK: Installing

    private static let installed = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/RetargetMicrophone.driver")
    private static var bundled: URL? { Bundle.main.url(forResource: "RetargetMicrophone", withExtension: "driver") }

    private static func version(_ driver: URL?) -> String? {
        guard let plist = driver?.appendingPathComponent("Contents/Info.plist") else { return nil }
        return NSDictionary(contentsOf: plist)?["CFBundleVersion"] as? String
    }

    /// Its row in the setup window; nil when this copy of the app carries no
    /// driver (a run outside the bundle).
    var permission: Permission? {
        guard Self.bundled != nil else { return nil }
        return Permission(name: String(localized: "Microphone (optional)"),
                          purpose: String(localized: "To use the other Mac's microphone while this Mac's lid is closed."),
                          pane: nil, button: String(localized: "Install…"), ask: { [unowned self] in install(); return true },
                          note: String(localized: "Asks for your password, and sound stops for a moment.")) {
            Self.version(Self.installed) == nil ? .optional : .allowed
        }
    }

    /// For those who installed it.
    func menuItems() -> [NSMenuItem] {
        guard let bundled = Self.version(Self.bundled), let installed = Self.version(Self.installed) else { return [] }
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        let remove = item(String(localized: "Remove Microphone…"), #selector(remove))
        return installed == bundled ? [remove] : [item(String(localized: "Update Microphone…"), #selector(install)), remove]
    }

    @objc private func install() {
        guard let source = Self.bundled else { return }
        let to = quoted(Self.installed.path)
        run("mkdir -p \(quoted(Self.installed.deletingLastPathComponent().path)) && rm -rf \(to) && ditto \(quoted(source.path)) \(to)"
                + " && chown -R root:wheel \(to) && killall coreaudiod",
            prompt: String(localized: "Retarget installs what it needs to use the other Mac's microphone."))
    }

    @objc private func remove() {
        run("rm -rf \(quoted(Self.installed.path)) && killall coreaudiod",
            prompt: String(localized: "Retarget removes its microphone from this Mac."))
    }

    /// macOS asks for the password, showing `prompt`; that is also where the
    /// user can still cancel.
    private func run(_ command: String, prompt: String) {
        func literal(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let script = "do shell script \(literal(command)) with prompt \(literal(prompt)) with administrator privileges"
        var error: NSDictionary?
        NSApp.activate(ignoringOtherApps: true)
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        guard let error else { return log("microphone driver changed") }
        log("microphone driver not changed: \(error)")
        if error[NSAppleScript.errorNumber] as? Int == -128 { return }  // cancelled at the password
        let failed = NSAlert()
        failed.messageText = String(localized: "That did not work.")
        failed.informativeText = error[NSAppleScript.errorMessage] as? String ?? ""
        failed.runModal()
    }
}

/// Runs on Core Audio's thread, so it is made outside the main actor.
private func playBlock(_ sound: SoundBuffer) -> AudioDeviceIOBlock {
    { _, _, _, output, _ in
        for buffer in UnsafeMutableAudioBufferListPointer(output) {
            guard let data = buffer.mData else { continue }
            sound.read(into: data.assumingMemoryBound(to: Float.self), count: Int(buffer.mDataByteSize) / 4)
        }
    }
}

private func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// Knows about the lid. Kept for as long as the app runs.
private let powerRoot = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

/// nil on a Mac without a lid.
private func isLidClosed() -> Bool? {
    IORegistryEntryCreateCFProperty(powerRoot, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool
}

// MARK: - Core Audio properties

private let system = AudioObjectID(kAudioObjectSystemObject)

private func address(_ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                               mElement: kAudioObjectPropertyElementMain)
}

private func value<T: BinaryInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T,
                                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
    var property = address(selector, scope: scope), result = fallback, size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutableBytes(of: &result) {
        AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!)
    } == noErr ? result : fallback
}

private func deviceID(uid: String) -> AudioObjectID {
    var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
    var uid = uid as CFString, device = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = withUnsafePointer(to: &uid) {
        AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
    }
    return status == noErr ? device : AudioObjectID(kAudioObjectUnknown)
}

private func devices() -> [AudioObjectID] {
    var property = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}
