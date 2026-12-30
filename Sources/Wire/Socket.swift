// Blocking TCP helpers shared by the sender, the receiver and the benchmark.

import Darwin
import Foundation

public struct WireError: Error, CustomStringConvertible {
    public let description: String
    init(_ what: String, _ code: Int32 = errno) {
        description = "\(what): \(String(cString: strerror(code)))"
    }
    public init(message: String) { description = message }
}

private func check(_ result: Int32, _ what: String) throws {
    if result < 0 { throw WireError(what) }
}

private func setOption(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) throws {
    var v = value
    try check(setsockopt(fd, level, name, &v, socklen_t(MemoryLayout<Int32>.size)), "setsockopt")
}

/// No SO_SNDBUF/SO_RCVBUF: setting them turns off macOS's buffer autotuning,
/// and large values exceed kern.ipc.maxsockbuf on older Macs (ENOBUFS).
private func tune(_ fd: Int32) throws {
    try setOption(fd, IPPROTO_TCP, TCP_NODELAY, 1)
    try setOption(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
}

public func sendAll(_ fd: Int32, _ base: UnsafeRawPointer, _ count: Int) throws {
    var offset = 0
    while offset < count {
        let n = send(fd, base + offset, count - offset, 0)
        if n < 0 {
            if errno == EINTR { continue }
            throw WireError("send")
        }
        offset += n
    }
}

/// Sends `segments` back to back without first copying them together
/// (sendmsg with an iovec array), in batches of at most IOV_MAX.
public func sendAll(_ fd: Int32, _ segments: [UnsafeRawBufferPointer]) throws {
    var vectors = segments.filter { $0.count > 0 }.map {
        iovec(iov_base: UnsafeMutableRawPointer(mutating: $0.baseAddress), iov_len: $0.count)
    }
    var next = 0
    while next < vectors.count {
        let batch = min(vectors.count - next, Int(IOV_MAX))
        let sent = vectors.withUnsafeMutableBufferPointer { all -> Int in
            var message = msghdr()
            message.msg_iov = all.baseAddress! + next
            message.msg_iovlen = Int32(batch)
            return sendmsg(fd, &message, 0)
        }
        if sent < 0 {
            if errno == EINTR { continue }
            throw WireError("send")
        }
        skipSent(sent, in: &vectors, from: &next)
    }
}

/// Moves past the first `sent` bytes of `vectors[next...]`: whole segments are
/// skipped, and one sent in part continues where it stopped.
func skipSent(_ sent: Int, in vectors: inout [iovec], from next: inout Int) {
    var left = sent
    while left > 0 {
        if left >= vectors[next].iov_len {
            left -= vectors[next].iov_len
            next += 1
        } else {
            vectors[next].iov_base += left
            vectors[next].iov_len -= left
            left = 0
        }
    }
}

/// Returns false on a clean EOF before any byte of this message arrived.
public func recvAll(_ fd: Int32, _ base: UnsafeMutableRawPointer, _ count: Int) throws -> Bool {
    var offset = 0
    while offset < count {
        let n = recv(fd, base + offset, count - offset, 0)
        if n < 0 {
            if errno == EINTR { continue }
            throw WireError("recv")
        }
        if n == 0 {
            if offset == 0 { return false }
            throw WireError(message: "connection closed mid-message")
        }
        offset += n
    }
    return true
}

/// Listens on every address, IPv4 and IPv6.
public func tcpListen(port: Int) throws -> Int32 {
    let fd = socket(AF_INET6, SOCK_STREAM, 0)
    try check(fd, "socket")
    try setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1)
    try setOption(fd, IPPROTO_IPV6, IPV6_V6ONLY, 0)
    var address = sockaddr_in6()
    address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    address.sin6_family = sa_family_t(AF_INET6)
    address.sin6_port = in_port_t(UInt16(port).bigEndian)
    address.sin6_addr = in6addr_any
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    try check(bound, "bind port \(port)")
    try check(listen(fd, 16), "listen")
    return fd
}

public func tcpAccept(_ listener: Int32) throws -> Int32 {
    while true {
        let fd = accept(listener, nil, nil)
        if fd >= 0 {
            // A peer that reset the connection before it was accepted fails
            // setsockopt (EINVAL): skip it, as anyone on the network could
            // otherwise fail this listener and leak a descriptor each time.
            if (try? tune(fd)) != nil { return fd }
            close(fd)
            continue
        }
        if errno != EINTR { throw WireError("accept") }
    }
}

/// Accepts only connections from a link-local address on `interface`, so
/// that no other network (Wi-Fi, Ethernet) can reach the listener: the
/// others are closed at once, with `refused` called for each. The interface
/// is looked up per connection, so it may appear after the listener does.
public func tcpAccept(_ listener: Int32, onlyOver interface: String, refused: () -> Void) throws -> Int32 {
    while true {
        let fd = try tcpAccept(listener)
        if isConnection(fd, over: interface) { return fd }
        close(fd)
        refused()
    }
}

/// `host` may be a scoped link-local address such as fe80::1%bridge0.
public func tcpConnect(host: String, port: Int) throws -> Int32 {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var list: UnsafeMutablePointer<addrinfo>?
    let status = getaddrinfo(host, String(port), &hints, &list)
    if status != 0 { throw WireError(message: "\(host): \(String(cString: gai_strerror(status)))") }
    defer { freeaddrinfo(list) }
    var lastError: Int32 = 0
    var entry = list
    while let info = entry?.pointee {
        let fd = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
        if fd >= 0 {
            if connect(fd, info.ai_addr, info.ai_addrlen) == 0 {
                do { try tune(fd) } catch { close(fd); throw error }
                return fd
            }
            lastError = errno
            close(fd)
        }
        entry = info.ai_next
    }
    throw WireError("connect to \(host):\(port)", lastError)
}

/// Whether a connection runs over `interface`, e.g. "bridge0", with the other
/// end at a link-local address there, as receivers found with Bonjour are reached.
public func isConnection(_ fd: Int32, over interface: String) -> Bool {
    var peer = sockaddr_in6()
    var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let status = withUnsafeMutablePointer(to: &peer) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
    }
    // Scope 0 is no interface, as is the index of one that does not exist.
    return status == 0 && peer.sin6_family == sa_family_t(AF_INET6)
        && peer.sin6_scope_id != 0 && peer.sin6_scope_id == if_nametoindex(interface)
}

public func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
