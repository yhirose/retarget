import Foundation
import SystemConfiguration

/// Watches whether a network interface has a link. On the Thunderbolt Bridge
/// that takes a Thunderbolt cable with a Mac that is on at the other end; a
/// plain USB cable gives none. An interface that does not exist has no link,
/// and is noticed if it appears later.
public final class LinkMonitor {
    private let key: CFString
    private let changed: @Sendable (Bool) -> Void
    private var store: SCDynamicStore?

    /// `changed` runs on `queue`, and may repeat the same state. Release the
    /// monitor on that queue too, so that no call is under way.
    public init?(interface: String, queue: DispatchQueue = .main, changed: @escaping @Sendable (Bool) -> Void) {
        key = "State:/Network/Interface/\(interface)/Link" as CFString
        self.changed = changed
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Retarget" as CFString, { _, _, info in
            guard let info else { return }
            let monitor = Unmanaged<LinkMonitor>.fromOpaque(info).takeUnretainedValue()
            monitor.changed(monitor.isUp)
        }, &context)
        guard let store, SCDynamicStoreSetNotificationKeys(store, [key] as CFArray, nil),
              SCDynamicStoreSetDispatchQueue(store, queue) else { return nil }
    }

    deinit {
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
    }

    public var isUp: Bool {
        let link = store.flatMap { SCDynamicStoreCopyValue($0, key) } as? [String: Any]
        return link?[kSCPropNetLinkActive as String] as? Bool ?? false
    }
}
