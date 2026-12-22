import Foundation
import Synchronization
@testable import PlusARD
@testable import PlusRFB

/// The loopback in each of the forms a flow can have.
enum LoopbackKind: CaseIterable {
    case ipv4
    case ipv6
    /// The loopback interface's own address for one link, which means
    /// nothing without the interface's number.
    case linkLocal

    var address: RemoteAddress {
        switch self {
        case .ipv4: RemoteAddress(bytes: [127, 0, 0, 1])!
        case .ipv6: RemoteAddress(bytes: [UInt8](repeating: 0, count: 15) + [1])!
        case .linkLocal: RemoteAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1],
                                       scope: if_nametoindex("lo0"))!
        }
    }

    var path: RemoteStreamPath { RemoteStreamPath(address: address, ownAddress: address) }
}

/// A UDP socket of the tests' own on the loopback, on a port the system
/// picks unless it is told one: the Mac's end of a flow, or somebody else's.
/// It is written with other calls than the flow, and does not block.
final class LoopbackSocket: Sendable {
    let port: UInt16
    private let descriptor: Int32

    /// `anyAddress`: not at the loopback address alone but at every one; for
    /// IPv6, IPv4's too. `option` is a socket option set before `bind`. Nil
    /// when the system refuses.
    init?(_ kind: LoopbackKind = .ipv4, port: UInt16 = 0, anyAddress: Bool = false, option: Int32? = nil) {
        let family = kind == .ipv4 ? AF_INET : AF_INET6
        let descriptor = socket(family, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        var on: Int32 = 1
        if let option { setsockopt(descriptor, SOL_SOCKET, option, &on, socklen_t(MemoryLayout<Int32>.size)) }
        // Longer packets than the system sends by itself.
        var room: Int32 = 200_000
        setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        let address = anyAddress ? [UInt8](repeating: 0, count: kind.address.bytes.count) : kind.address.bytes
        let isBound = Self.withName(address, scope: anyAddress ? 0 : kind.address.scope, port: port) {
            bind(descriptor, $0, $1) == 0
        }
        guard isBound, let bound = Self.port(of: descriptor) else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        self.port = bound
        self.kind = kind
    }

    private let kind: LoopbackKind

    deinit { close(descriptor) }

    /// Sends to a port at the same address, or at `other`'s. False when the
    /// system refuses the packet.
    @discardableResult
    func send(_ bytes: [UInt8], to port: UInt16, at other: LoopbackKind? = nil) -> Bool {
        let address = (other ?? kind).address
        return Self.withName(address.bytes, scope: address.scope, port: port) {
            sendto(descriptor, bytes, bytes.count, 0, $0, $1) == bytes.count
        }
    }

    /// The next packet and the port it came from; nil when none comes in
    /// time.
    func receive(seconds: Double = 20) -> (bytes: [UInt8], port: UInt16)? {
        let deadline = Date().addingTimeInterval(seconds)
        var block = [UInt8](repeating: 0, count: 65_536)
        repeat {
            var name = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let count = withUnsafeMutablePointer(to: &name) { name in
                name.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &block, block.count, 0, $0, &length)
                }
            }
            // The port has the same place in both kinds of name.
            if count >= 0 { return (Array(block[..<count]), UInt16(bigEndian: name.sin6_port)) }
            usleep(500)
        } while Date() < deadline
        return nil
    }

    /// The descriptors of this process that are UDP sockets with this local
    /// port, or with any when it is nil: how a test reaches the socket of a
    /// flow, and counts them.
    static func descriptors(port: UInt16? = nil) -> [Int32] {
        // The table can have a million places; a test run uses few of them.
        (0..<min(getdtablesize(), 2_048)).filter { descriptor in
            var type: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &length) == 0, type == SOCK_DGRAM,
                  let bound = Self.port(of: descriptor) else { return false }
            return port == nil || bound == port
        }
    }

    /// The local port of an Internet socket.
    private static func port(of descriptor: Int32) -> UInt16? {
        var name = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let status = withUnsafeMutablePointer(to: &name) { name in
            name.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard status == 0, [AF_INET, AF_INET6].contains(Int32(name.sin6_family)) else { return nil }
        return UInt16(bigEndian: name.sin6_port)
    }

    private static func withName(_ address: [UInt8], scope: UInt32, port: UInt16,
                                 _ body: (UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Bool {
        var name = [UInt8](repeating: 0, count: address.count == 4 ? 16 : 28)
        name[0] = UInt8(name.count)
        name[1] = UInt8(address.count == 4 ? AF_INET : AF_INET6)
        name[2] = UInt8(port >> 8)
        name[3] = UInt8(port & 0xff)
        let at = address.count == 4 ? 4 : 8
        name.replaceSubrange(at..<at + address.count, with: address)
        if address.count == 16 { withUnsafeBytes(of: scope) { name.replaceSubrange(24..<28, with: $0) } }
        return name.withUnsafeBytes { raw in
            body(raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(raw.count))
        }
    }
}

/// Owns the queue of a flow and writes down what the flow reports.
final class FlowRecorder: Sendable {
    struct Record {
        var packets: [FlowPacket] = []
        /// How many packets, and how many bytes, each event brought.
        var turns: [(packets: Int, bytes: Int)] = []
        var ends: [MediaFlowEnd] = []
        var eventsAfterTheEnd = 0
        var eventsOffQueue = 0
        /// The longest time between a packet's arrival and its event.
        var longestWait: UInt64 = 0
    }

    let queue = DispatchSerialQueue(label: "plusard.tests.flow")
    private let key = DispatchSpecificKey<Bool>()
    private let state = Mutex(Record())
    private let keepsPackets: Bool
    private let react: @Sendable (MediaFlowEvent) -> Void

    /// `react` runs on the queue behind the writing down. A flood is written
    /// down without its packets.
    init(keepsPackets: Bool = true, react: @escaping @Sendable (MediaFlowEvent) -> Void = { _ in }) {
        self.keepsPackets = keepsPackets
        self.react = react
        queue.setSpecific(key: key, value: true)
    }

    var record: Record { state.withLock { $0 } }
    var bytes: [[UInt8]] { state.withLock { $0.packets.map(\.bytes) } }

    func handle(_ event: MediaFlowEvent) {
        let now = DispatchTime.now().uptimeNanoseconds
        let isOnQueue = DispatchQueue.getSpecific(key: key) == true
        state.withLock { record in
            if !isOnQueue { record.eventsOffQueue += 1 }
            if !record.ends.isEmpty { record.eventsAfterTheEnd += 1 }
            switch event {
            case .packets(let packets):
                if keepsPackets { record.packets += packets }
                record.turns.append((packets.count, packets.reduce(0) { $0 + $1.bytes.count }))
                for packet in packets where packet.arrival < now {
                    record.longestWait = max(record.longestWait, now - packet.arrival)
                }
            case .ended(let end):
                record.ends.append(end)
            }
        }
        react(event)
    }

    /// Opens a flow from this recorder's queue to a socket of the test's.
    func open(to mac: LoopbackSocket, _ kind: LoopbackKind = .ipv4, wantedPort: UInt16 = 0,
              limits: ARDLimits = .standard, beforeConnect: (UInt16) -> Void = { _ in }) throws -> MediaFlow {
        try MediaFlow(path: kind.path, port: mac.port, wantedPort: wantedPort, queue: queue, limits: limits,
                      beforeConnect: beforeConnect) { self.handle($0) }
    }

    /// Waits until the record is as `condition` wants it. A minute, which
    /// only a test that fails will need.
    func wait(seconds: Double = 60, until condition: (Record) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !state.withLock({ condition($0) }) {
            guard Date() < deadline else { return false }
            usleep(500)
        }
        return true
    }

    /// Waits for the end, and then until everything on the queue has run.
    func waitForEnd() -> Bool {
        defer { queue.sync {} }
        return wait { !$0.ends.isEmpty }
    }

    /// Keeps the queue busy until the returned call: a consumer that does
    /// not come back.
    func block() -> () -> Void {
        let entered = DispatchSemaphore(value: 0)
        let left = DispatchSemaphore(value: 0)
        queue.async {
            entered.signal()
            left.wait()
        }
        entered.wait()
        return { left.signal() }
    }
}

/// Packets with a number in them, as a Mac's screen would fill the network:
/// 60 pictures a second in four strips, each strip in one burst. Of every 60
/// pictures the first is a key picture of 120 packets a strip, the size of
/// the largest one seen (ard.md 32.4, row 65); the others have 8.
enum NumberedPackets {
    static let burstsPerSecond = 240
    static let size = 1_368

    static func packets(inBurst burst: Int) -> Int { burst % 240 < 4 ? 120 : 8 }

    /// So many bytes, of which the first four are the number and the others
    /// follow from it.
    static func packet(_ number: Int, size: Int = size) -> [UInt8] {
        var bytes = [UInt8](repeating: filling(number), count: size)
        withUnsafeBytes(of: UInt32(number).bigEndian) { bytes.replaceSubrange(0..<4, with: $0) }
        return bytes
    }

    /// The number of a packet that is as it was sent, else nil.
    static func number(of bytes: [UInt8], size: Int = size) -> Int? {
        guard bytes.count == size else { return nil }
        let number = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        let last = [UInt8](repeating: filling(number), count: size - 4)
        return bytes.withUnsafeBytes { memcmp($0.baseAddress! + 4, last, size - 4) } == 0 ? number : nil
    }

    private static func filling(_ number: Int) -> UInt8 { UInt8(truncatingIfNeeded: number &* 37 &+ 11) }
}
