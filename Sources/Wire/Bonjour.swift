// Bonjour: the receiver advertises itself, the sender looks for it on the
// Thunderbolt Bridge only (uncompressed frames need that link; Wi-Fi would
// find the same Mac but could never carry them).

import Darwin
import dnssd
import Foundation

extension Wire {
    public static let serviceType = "_retarget._tcp"
    /// The Thunderbolt Bridge interface the sender looks for receivers on.
    public static let bridgeInterface = "bridge0"
}

/// Advertises a receiver under this Mac's computer name on every interface:
/// tied to the Thunderbolt Bridge's index, it would be lost whenever that
/// interface came or went. The receiver accepts connections over the bridge
/// only, so elsewhere this shows just the name and port. `info` goes in the
/// TXT record, so senders know before connecting whether they can.
public final class ServiceAdvertiser {
    private var ref: DNSServiceRef?
    private let registered: (DNSServiceErrorType) -> Void

    /// `registered` gets the outcome on the main queue: kDNSServiceErr_NoError,
    /// or for instance kDNSServiceErr_PolicyDenied without Local Network access.
    public init(port: Int, info: ReceiverInfo, registered: @escaping (DNSServiceErrorType) -> Void = { _ in }) throws {
        self.registered = registered
        let context = Unmanaged.passUnretained(self).toOpaque()
        let txt = info.txtRecord
        let status = DNSServiceRegister(&ref, 0, 0, nil, Wire.serviceType, nil, nil,
                                        UInt16(port).bigEndian, UInt16(txt.count), txt, { _, _, error, _, _, _, context in
            guard let context else { return }
            // Held here: `registered` may drop the advertiser.
            let advertiser = Unmanaged<ServiceAdvertiser>.fromOpaque(context).takeUnretainedValue()
            advertiser.registered(error)
        }, context)
        guard status == kDNSServiceErr_NoError, let ref else {
            throw WireError(message: "Bonjour registration failed (\(status))")
        }
        DNSServiceSetDispatchQueue(ref, .main)
    }

    deinit {
        if let ref { DNSServiceRefDeallocate(ref) }
    }
}

/// A receiver found on the Thunderbolt Bridge.
public struct FoundReceiver: Equatable, Sendable {
    public let name: String
    /// Numeric and scoped, ready for tcpConnect, e.g. "fe80::1%bridge0".
    public let host: String
    public let port: Int
    /// What it says about itself (protocols, version).
    public let info: ReceiverInfo

    public init(name: String, host: String, port: Int, info: ReceiverInfo) {
        self.name = name; self.host = host; self.port = port; self.info = info
    }
}

/// Browses for receivers on one interface and resolves each to an IPv6
/// address on that interface. Callbacks run on the main queue; `failed` gets
/// browse errors, such as kDNSServiceErr_PolicyDenied without Local Network access.
public final class ReceiverBrowser {
    private let interfaceIndex: UInt32
    private let interfaceName: String
    private let found: (FoundReceiver) -> Void
    private let lost: (String) -> Void
    private let failed: (DNSServiceErrorType) -> Void
    private let trace: (String) -> Void
    private var browseRef: DNSServiceRef?
    private var lookups: [String: Lookup] = [:]

    public init?(interface: String, found: @escaping (FoundReceiver) -> Void, lost: @escaping (String) -> Void,
                 failed: @escaping (DNSServiceErrorType) -> Void = { _ in }, trace: @escaping (String) -> Void = { _ in }) {
        interfaceIndex = if_nametoindex(interface)
        guard interfaceIndex != 0 else { return nil }
        interfaceName = interface
        self.found = found
        self.lost = lost
        self.failed = failed
        self.trace = trace
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceBrowse(&browseRef, 0, interfaceIndex, Wire.serviceType, nil, { _, flags, _, error, name, type, domain, context in
            guard let context else { return }
            guard error == kDNSServiceErr_NoError, let name, let type, let domain else {
                let browser = Unmanaged<ReceiverBrowser>.fromOpaque(context).takeUnretainedValue()
                browser.trace("browse error \(error)")
                return browser.failed(error)
            }
            let browser = Unmanaged<ReceiverBrowser>.fromOpaque(context).takeUnretainedValue()
            browser.browsed(added: flags & kDNSServiceFlagsAdd != 0, name: String(cString: name),
                            type: String(cString: type), domain: String(cString: domain))
        }, context)
        guard status == kDNSServiceErr_NoError, let browseRef else { return nil }
        DNSServiceSetDispatchQueue(browseRef, .main)
    }

    deinit {
        if let browseRef { DNSServiceRefDeallocate(browseRef) }
    }

    private func browsed(added: Bool, name: String, type: String, domain: String) {
        trace("browse: \(added ? "add" : "remove") \(name)")
        lookups[name] = nil
        guard added else { return lost(name) }
        lookups[name] = Lookup(name: name, type: type, domain: domain, interfaceIndex: interfaceIndex,
                               interfaceName: interfaceName, trace: trace) { [weak self] receiver in
            self?.lookups[name] = nil
            self?.found(receiver)
        }
    }
}

/// Resolves one service to host and port, then the host to an IPv6 address,
/// both restricted to the browsing interface.
private final class Lookup {
    private let name: String
    private let interfaceIndex: UInt32
    private let interfaceName: String
    private let done: (FoundReceiver) -> Void
    private let trace: (String) -> Void
    private var resolveRef: DNSServiceRef?
    private var addressRef: DNSServiceRef?
    private var port = 0
    private var info = ReceiverInfo(accepts: nil, version: nil)

    init(name: String, type: String, domain: String, interfaceIndex: UInt32, interfaceName: String,
         trace: @escaping (String) -> Void, done: @escaping (FoundReceiver) -> Void) {
        self.trace = trace
        self.name = name
        self.interfaceIndex = interfaceIndex
        self.interfaceName = interfaceName
        self.done = done
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceResolve(&resolveRef, 0, interfaceIndex, name, type, domain, { _, _, _, error, _, host, port, txtLength, txt, context in
            guard let context else { return }
            let lookup = Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError, let host else { return lookup.trace("resolve error \(error)") }
            let info = ReceiverInfo(txtRecord: UnsafeRawBufferPointer(start: txt, count: txt == nil ? 0 : Int(txtLength)))
            lookup.resolved(host: String(cString: host), port: Int(UInt16(bigEndian: port)), info: info)
        }, context)
        if status == kDNSServiceErr_NoError, let resolveRef { DNSServiceSetDispatchQueue(resolveRef, .main) }
    }

    deinit {
        if let resolveRef { DNSServiceRefDeallocate(resolveRef) }
        if let addressRef { DNSServiceRefDeallocate(addressRef) }
    }

    private func resolved(host: String, port: Int, info: ReceiverInfo) {
        trace("resolved \(name) to \(host):\(port), \(info)")
        guard addressRef == nil else { return }
        self.port = port
        self.info = info
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceGetAddrInfo(&addressRef, 0, interfaceIndex, DNSServiceProtocol(kDNSServiceProtocol_IPv6), host, { _, flags, _, error, _, address, _, context in
            guard let context else { return }
            let lookup = Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError, let address else { return lookup.trace("address error \(error)") }
            lookup.trace("address \(flags & kDNSServiceFlagsAdd != 0 ? "add" : "remove") family \(address.pointee.sa_family)")
            if flags & kDNSServiceFlagsAdd != 0 { lookup.addressed(address) }
        }, context)
        if status == kDNSServiceErr_NoError, let addressRef { DNSServiceSetDispatchQueue(addressRef, .main) }
    }

    private func addressed(_ address: UnsafePointer<sockaddr>) {
        guard address.pointee.sa_family == sa_family_t(AF_INET6) else { return }
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return }
        var host = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // Link-local addresses only work with their interface attached.
        if host.hasPrefix("fe80"), !host.contains("%") { host += "%\(interfaceName)" }
        done(FoundReceiver(name: name, host: host, port: port, info: info))
    }
}
