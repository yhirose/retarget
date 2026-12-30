// Which senders and receivers can talk to each other, known before they try:
// the receiver says in its Bonjour TXT record which protocols it serves and
// which version it is, so a sender never connects to one it cannot talk to,
// and can say which Mac needs the update.
//
// Fixed since 1.0, because every later version reads what 1.0 advertises and
// 1.0 reads what every later version advertises: the keys "accepts" and
// "version", the comma-separated list, and the protocol ID's form.

import dnssd
import Foundation

extension Wire {
    /// Names every message format at once, e.g. "RTG2.FRM4". A change to any
    /// message, input included, changes a magic (see Protocol.swift), so it
    /// changes this too.
    public static let protocolID = "\(magicText(helloMagic)).\(magicText(frameMagic))"
}

/// A magic as the four ASCII bytes it is on the wire (little-endian).
func magicText(_ magic: UInt32) -> String {
    String(decoding: withUnsafeBytes(of: magic.littleEndian) { Array($0) }, as: UTF8.self)
}

/// What a receiver says about itself in its Bonjour TXT record.
public struct ReceiverInfo: Equatable, Sendable {
    /// The protocol IDs it serves; nil when it does not say (before 1.0).
    public let accepts: [String]?
    /// Its app version, e.g. "1.2"; nil when it does not say.
    public let version: String?

    public init(accepts: [String]?, version: String?) {
        self.accepts = accepts?.isEmpty == true ? nil : accepts
        self.version = version?.isEmpty == true ? nil : version
    }

    /// Whether a sender speaking Wire.protocolID can stream to it. A receiver
    /// that does not say is tried, as before 1.0: the hello settles it.
    public var isCompatible: Bool { accepts?.contains(Wire.protocolID) ?? true }

    public var txtRecord: [UInt8] {
        var record = TXTRecordRef()
        TXTRecordCreate(&record, 0, nil)
        defer { TXTRecordDeallocate(&record) }
        func set(_ key: String, _ value: String?) {
            guard let value else { return }
            let bytes = Array(value.utf8)
            _ = TXTRecordSetValue(&record, key, UInt8(min(bytes.count, 255 - key.utf8.count - 1)), bytes)
        }
        set("accepts", accepts?.joined(separator: ","))
        set("version", version)
        guard let bytes = TXTRecordGetBytesPtr(&record) else { return [] }
        return Array(UnsafeRawBufferPointer(start: bytes, count: Int(TXTRecordGetLength(&record))))
    }

    public init(txtRecord: UnsafeRawBufferPointer) {
        func value(_ key: String) -> String? {
            guard let base = txtRecord.baseAddress, txtRecord.count <= Int(UInt16.max) else { return nil }
            var length: UInt8 = 0
            // Values carry a length and no terminating NUL; a key without "=" has none.
            guard let pointer = TXTRecordGetValuePtr(UInt16(txtRecord.count), base, key, &length) else { return nil }
            return String(decoding: UnsafeRawBufferPointer(start: pointer, count: Int(length)), as: UTF8.self)
        }
        self.init(accepts: value("accepts")?.split(separator: ",").map(String.init), version: value("version"))
    }
}
