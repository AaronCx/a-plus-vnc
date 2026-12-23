import Foundation
import PlusRFB
import Synchronization

/// One UDP packet of a media flow, as it came from the network.
struct FlowPacket: Equatable, Sendable {
    /// The whole packet in an array of its own, so that it can be opened
    /// where it lies (docs/protocol/ard.md 22).
    var bytes: [UInt8]
    /// When the system received it, in nanoseconds of the uptime clock:
    /// `DispatchTime`'s. Not when it was read.
    let arrival: UInt64
}

/// What a `MediaFlow` reports, on its queue.
enum MediaFlowEvent: Equatable, Sendable {
    /// What one turn read, in the order it came; never empty.
    case packets([FlowPacket])
    /// The flow is over, its socket closed and its port free again. Comes
    /// exactly once, and nothing follows.
    case ended(MediaFlowEnd)
}

enum MediaFlowEnd: Equatable, Sendable {
    /// `cancel()` was called, or nobody held the flow any more.
    case cancelled
    /// The system took the socket away, as it may from an app in the
    /// background. The number is the system's error, 0 when it named none.
    case socketTaken(Int32)
    /// Row 91: no send was let out for so long, with this error the last
    /// time, and nothing had ever come.
    case refused(Int32)
}

/// Why a flow could not be opened.
struct MediaFlowFailure: Error, Equatable {
    enum Step: Sendable { case socket, options, bind, connect }
    let step: Step
    /// The system's error.
    let code: Int32
}

/// What a flow has counted since it was opened.
struct MediaFlowCounts: Equatable, Sendable {
    /// Handed on.
    var packets = 0
    var bytes = 0
    /// Dropped (row 56): longer than allowed, empty, or not from the Mac's
    /// address and port.
    var tooLong = 0
    var empty = 0
    var foreign = 0
    /// Turns that stopped at row 90's bound, with more to read.
    var fullTurns = 0
    var sent = 0
    /// Packets of ours that did not leave.
    var unsent = 0
    /// Errors that the flow outlived.
    var passingErrors = 0
}

/// One UDP flow of a High Performance session, between one port of the Mac
/// and one of ours (docs/protocol/ard.md 21). With `NetworkByteStream`, the
/// only place where the package opens a socket.
///
/// It is open once `init` returns and has sent nothing. It reads when
/// packets have come, a bounded part at a time, so that a flood leaves the
/// queue room for everything else on it, and hands them to `handler` within
/// that same turn: nothing piles up here. While the handler is busy, packets
/// wait in the socket, and the system drops what finds no room there.
/// Whoever is about to act on the time asks for those first, with `read`.
///
/// It knows nothing of what is in a packet: that a packet comes from the
/// Mac's address proves nothing (21.2, item 6).
///
/// `handler` is called on `queue`; `send`, `cancel` and what can be read are
/// for any thread. The first call can come before `init` has returned, so
/// before anybody has stored the flow. A flow that is let go ends like one that
/// is cancelled; a handler that holds the flow's owner keeps it from being let
/// go, and then only `cancel` ends it.
final class MediaFlow: Sendable {
    private let socket: MediaSocket
    private let source: any DispatchSourceRead

    /// Opens a flow to `port` at the address `path` reached, from the
    /// address it leaves from. When another program has `wantedPort`, the
    /// system chooses one, and `hasWantedPort` is false: the Mac will not
    /// find us there (21.2, item 2).
    ///
    /// `beforeConnect` is for a test: it is told our port while the socket
    /// still takes packets from anybody.
    init(path: RemoteStreamPath, port: UInt16, wantedPort: UInt16, queue: DispatchSerialQueue,
         limits: ARDLimits = .standard, beforeConnect: (UInt16) -> Void = { _ in },
         handler: @escaping @Sendable (MediaFlowEvent) -> Void) throws(MediaFlowFailure) {
        let socket = try MediaSocket(path: path, port: port, wantedPort: wantedPort, limits: limits,
                                     beforeConnect: beforeConnect)
        self.socket = socket
        source = socket.makeSource(on: queue)
        // `handler` is kept by these two alone, which the system lets go of
        // at the end.
        source.setEventHandler { [weak self] in self?.turn(handler) }
        // The system runs this once, after the last event handler has
        // returned: the one moment at which the descriptor may be closed.
        source.setCancelHandler { handler(.ended(socket.close())) }
        source.activate()
    }

    deinit { source.cancel() }

    var localPort: UInt16 { socket.localPort }
    var hasWantedPort: Bool { socket.hasWantedPort }
    /// The room the system gave to packets that wait (row 89).
    var receiveBufferBytes: Int { socket.receiveBufferBytes }
    var counts: MediaFlowCounts { socket.counts }

    /// Sends one packet to the Mac. False when it did not leave: it is not
    /// kept, because the next report says the same and better.
    @discardableResult
    func send(_ packet: [UInt8]) -> Bool {
        let outcome = socket.send(packet)
        if outcome.isOver { source.cancel() }
        return outcome.hasLeft
    }

    /// Ends the flow. `.ended` follows on the queue. Called on the queue, it
    /// is the only thing that follows; from another thread, packets that are
    /// being handed over still arrive.
    func cancel() {
        socket.end(as: .cancelled)
        source.cancel()
    }

    /// Reads what waits in the socket, as one turn does, for an owner on the
    /// flow's queue: `handler` is not called for these packets. `isEmptied` is
    /// false when the bound was reached and more may be there. When the flow
    /// turns out to be over, `.ended` follows as ever.
    func read() -> (packets: [FlowPacket], isEmptied: Bool) {
        let turn = socket.read()
        if turn.isOver { source.cancel() }
        return (turn.packets, turn.isEmptied || turn.isOver)
    }

    private func turn(_ handler: (MediaFlowEvent) -> Void) {
        let turn = socket.read()
        if !turn.packets.isEmpty { handler(.packets(turn.packets)) }
        if turn.isOver { source.cancel() }
    }
}

/// The connected UDP socket of one flow (21.5).
///
/// Its descriptor is used and closed with one lock held, and is gone from
/// here once it is closed. So no call can reach a number that the system has
/// given to somebody else since, whichever thread it comes from.
private final class MediaSocket: Sendable {
    private struct State {
        /// Nil once closed.
        var descriptor: Int32?
        /// Why the flow ends; the first reason counts.
        var end: MediaFlowEnd?
        var counts = MediaFlowCounts()
        /// Row 91: the last of the sends that were refused in a row, and how
        /// long that has been so.
        var refused: (at: UInt64, wait: UInt64)?
        /// Room for one packet, its sender and the system's words about it.
        var block: [UInt8]
    }

    /// What `open` made.
    private struct Opened {
        var descriptor: Int32
        var localPort: UInt16
        var hasWantedPort: Bool
        var receiveBufferBytes: Int
    }

    let localPort: UInt16
    let hasWantedPort: Bool
    let receiveBufferBytes: Int
    private let mac: RemoteAddress
    private let macPort: UInt16
    private let limits: ARDLimits
    /// In nanoseconds since the start, as every time here.
    private let openedAt: UInt64
    private let state: Mutex<State>

    init(path: RemoteStreamPath, port: UInt16, wantedPort: UInt16, limits: ARDLimits,
         beforeConnect: (UInt16) -> Void) throws(MediaFlowFailure) {
        openedAt = Self.now()
        let opened = try Self.open(path: path, port: port, wantedPort: wantedPort, limits: limits,
                                   beforeConnect: beforeConnect)
        localPort = opened.localPort
        hasWantedPort = opened.hasWantedPort
        receiveBufferBytes = opened.receiveBufferBytes
        mac = path.address
        macPort = port
        self.limits = limits
        let block = [UInt8](repeating: 0, count: limits.mediaPacketBytes + Self.nameBytes + Self.wordsBytes)
        state = Mutex(State(descriptor: opened.descriptor, block: block))
    }

    var counts: MediaFlowCounts { state.withLock { $0.counts } }

    /// The caller owns the source and calls `close` from its cancel handler.
    func makeSource(on queue: DispatchSerialQueue) -> any DispatchSourceRead {
        state.withLock { state in
            // Open since `init`; -1 is what the system takes for no
            // descriptor.
            DispatchSource.makeReadSource(fileDescriptor: state.descriptor ?? -1, queue: queue)
        }
    }

    func end(as end: MediaFlowEnd) {
        state.withLock { $0.end = $0.end ?? end }
    }

    /// Closes the descriptor and says why the flow is over. Also after
    /// `EBADF`: a socket whose resources the system has taken still has its
    /// descriptor, and closing it is all that is left to do (21.5).
    func close() -> MediaFlowEnd {
        state.withLock { state in
            if let descriptor = state.descriptor { Darwin.close(descriptor) }
            state.descriptor = nil
            return state.end ?? .cancelled
        }
    }

    // MARK: Opening

    private static func open(path: RemoteStreamPath, port: UInt16, wantedPort: UInt16, limits: ARDLimits,
                             beforeConnect: (UInt16) -> Void) throws(MediaFlowFailure) -> Opened {
        let descriptor = Darwin.socket(path.address.isIPv4 ? AF_INET : AF_INET6, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw MediaFlowFailure(step: .socket, code: errno) }
        do throws(MediaFlowFailure) {
            try setOptions(of: descriptor, isIPv4: path.address.isIPv4)
            let receiveBufferBytes = askForRoom(descriptor, limits)

            // Never SO_REUSEADDR or SO_REUSEPORT: without them the system
            // refuses a port that somebody has.
            var hasWantedPort = true
            var status = withName(path.ownAddress, wantedPort) { bind(descriptor, $0, $1) }
            if status != 0, errno == EADDRINUSE {
                hasWantedPort = false
                status = withName(path.ownAddress, 0) { bind(descriptor, $0, $1) }
            }
            guard status == 0, let localPort = localPort(of: descriptor) else {
                throw MediaFlowFailure(step: .bind, code: errno)
            }
            beforeConnect(localPort)
            guard withName(path.address, port, { connect(descriptor, $0, $1) }) == 0 else {
                throw MediaFlowFailure(step: .connect, code: errno)
            }
            return Opened(descriptor: descriptor, localPort: localPort, hasWantedPort: hasWantedPort,
                          receiveBufferBytes: receiveBufferBytes)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private static func setOptions(of descriptor: Int32, isIPv4: Bool) throws(MediaFlowFailure) {
        // Without these three a reading could hold the queue for good, and
        // a send on a socket that was taken away would end the program.
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              set(SO_NOSIGPIPE, to: 1, of: descriptor),
              // The same port for IPv4 is not ours to take.
              isIPv4 || set(IPV6_V6ONLY, to: 1, of: descriptor, level: IPPROTO_IPV6) else {
            throw MediaFlowFailure(step: .options, code: errno)
        }
        // The flow works without these two.
        set(SO_TIMESTAMP_MONOTONIC, to: 1, of: descriptor)
        set(SO_NET_SERVICE_TYPE, to: NET_SERVICE_TYPE_VI, of: descriptor)
    }

    @discardableResult
    private static func set(_ option: Int32, to value: Int32, of descriptor: Int32,
                            level: Int32 = SOL_SOCKET) -> Bool {
        var value = value
        return setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// Row 89. What the system gives need not be what it was asked for, so
    /// it is asked what it gave.
    private static func askForRoom(_ descriptor: Int32, _ limits: ARDLimits) -> Int {
        var wanted = limits.flowBufferBytes
        while wanted >= limits.flowBufferMinimum, !set(SO_RCVBUF, to: Int32(clamping: wanted), of: descriptor) {
            wanted /= 2
        }
        var given: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &given, &length) == 0 else { return 0 }
        return Int(given)
    }

    /// `address` and `port` in the form the system's calls take.
    private static func withName(_ address: RemoteAddress, _ port: UInt16,
                                 _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        func passed<Name>(_ name: Name) -> Int32 {
            withUnsafePointer(to: name) { name in
                name.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<Name>.size))
                }
            }
        }
        if address.isIPv4 {
            var name = sockaddr_in()
            name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            name.sin_family = sa_family_t(AF_INET)
            name.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &name.sin_addr) { $0.copyBytes(from: address.bytes) }
            return passed(name)
        }
        var name = sockaddr_in6()
        name.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        name.sin6_family = sa_family_t(AF_INET6)
        name.sin6_port = port.bigEndian
        name.sin6_scope_id = address.scope
        withUnsafeMutableBytes(of: &name.sin6_addr) { $0.copyBytes(from: address.bytes) }
        return passed(name)
    }

    private static func localPort(of descriptor: Int32) -> UInt16? {
        var name = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let status = withUnsafeMutablePointer(to: &name) { name in
            name.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard status == 0 else { return nil }
        return withUnsafeBytes(of: name) { port(in: $0) }
    }

    // MARK: Names, as the system writes them

    // <netinet/in.h>: a length, a family and the port in both kinds; then
    // the 4 bytes of an IPv4 address, or 4 bytes of the flow, the 16 of an
    // IPv6 address and the interface.
    private static let nameBytes = MemoryLayout<sockaddr_storage>.size

    private static func port(in name: UnsafeRawBufferPointer) -> UInt16 {
        name.loadUnaligned(fromByteOffset: 2, as: UInt16.self).bigEndian
    }

    /// Whether a packet's sender is the Mac's address and port.
    private func isMac(_ name: UnsafeRawBufferPointer) -> Bool {
        guard Int32(name[1]) == (mac.isIPv4 ? AF_INET : AF_INET6), Self.port(in: name) == macPort else { return false }
        let at = mac.isIPv4 ? 4 : 8
        return name[at..<at + mac.bytes.count].elementsEqual(mac.bytes)
            && (mac.scope == 0 || name.loadUnaligned(fromByteOffset: 24, as: UInt32.self) == mac.scope)
    }

    // MARK: Reading

    /// Row 90: reads until nothing is left or the bound is reached. When
    /// more is left, the source fires again, behind everything that waits
    /// for the queue by then.
    func read() -> (packets: [FlowPacket], isEmptied: Bool, isOver: Bool) {
        state.withLock { state in
            guard let descriptor = state.descriptor, state.end == nil else { return ([], true, true) }
            var packets: [FlowPacket] = []
            var bytes = 0
            var failures = 0
            var lastError: Int32 = 0
            var isEmptied = false
            readings: for _ in 0..<limits.flowReadings where bytes < limits.flowBytesRead {
                switch receive(descriptor, &state.block) {
                case .packet(let packet):
                    packets.append(packet)
                    bytes += packet.bytes.count
                case .dropped(let reason):
                    state.counts[keyPath: reason] += 1
                case .nothing:
                    isEmptied = true
                    break readings
                case .failed(let code) where Self.isPassing(code):
                    failures += 1
                    lastError = code
                case .failed(let code):
                    state.end = .socketTaken(code)
                    break readings
                }
            }
            if failures == limits.flowReadings { state.end = .socketTaken(lastError) }
            state.counts.packets += packets.count
            state.counts.bytes += bytes
            state.counts.passingErrors += failures
            if !isEmptied, state.end == nil { state.counts.fullTurns += 1 }
            return (packets, isEmptied, state.end != nil)
        }
    }

    private enum Reading {
        case packet(FlowPacket)
        case dropped(WritableKeyPath<MediaFlowCounts, Int>)
        /// The socket is empty.
        case nothing
        /// The system's error, or 0 when the socket gives nothing any more.
        case failed(Int32)
    }

    /// One call of the system, which copies the packet out of the kernel,
    /// and one more copy into an array of the right size.
    private func receive(_ descriptor: Int32, _ block: inout [UInt8]) -> Reading {
        block.withUnsafeMutableBytes { block in
            let name = UnsafeMutableRawBufferPointer(rebasing: block[limits.mediaPacketBytes...].prefix(Self.nameBytes))
            let words = UnsafeMutableRawBufferPointer(rebasing: block.suffix(Self.wordsBytes))
            var content = iovec(iov_base: block.baseAddress, iov_len: limits.mediaPacketBytes)
            return withUnsafeMutablePointer(to: &content) { content in
                var message = msghdr()
                message.msg_name = name.baseAddress
                message.msg_namelen = socklen_t(name.count)
                message.msg_iov = content
                message.msg_iovlen = 1
                message.msg_control = words.baseAddress
                message.msg_controllen = socklen_t(words.count)
                let count = recvmsg(descriptor, &message, 0)
                guard count >= 0 else { return errno == EAGAIN ? .nothing : .failed(errno) }
                // An empty packet has a sender; the end of a socket has none.
                guard count > 0 || message.msg_namelen > 0 else { return .failed(0) }
                guard message.msg_namelen > 0, isMac(UnsafeRawBufferPointer(name)) else { return .dropped(\.foreign) }
                guard message.msg_flags & MSG_TRUNC == 0 else { return .dropped(\.tooLong) }
                guard count > 0 else { return .dropped(\.empty) }
                let said = UnsafeRawBufferPointer(rebasing: words.prefix(Int(message.msg_controllen)))
                return .packet(FlowPacket(bytes: Array(block.prefix(count)), arrival: arrival(said)))
            }
        }
    }

    // MARK: The time of arrival

    /// Room for the one thing the socket was asked to say about a packet:
    /// the header of `<sys/socket.h>`, 12 bytes, and 8 bytes of time.
    private static let wordsBytes = 32

    private func arrival(_ words: UnsafeRawBufferPointer) -> UInt64 {
        let now = Self.now()
        guard words.count >= 20, words.loadUnaligned(as: UInt32.self) >= 20,
              words.loadUnaligned(fromByteOffset: 4, as: Int32.self) == SOL_SOCKET,
              words.loadUnaligned(fromByteOffset: 8, as: Int32.self) == SCM_TIMESTAMP_MONOTONIC else {
            return now
        }
        let stamp = Self.nanoseconds(words.loadUnaligned(fromByteOffset: 12, as: UInt64.self))
        return (openedAt...max(openedAt, now)).contains(stamp) ? stamp : now
    }

    private static let timebase = {
        var timebase = mach_timebase_info()
        mach_timebase_info(&timebase)
        return timebase
    }()

    private static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        // The ticks come from the kernel, and a number that is no time must
        // not end the program: a quotient has to fit.
        let product = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
        guard product.high < UInt64(timebase.denom) else { return .max }
        return UInt64(timebase.denom).dividingFullWidth(product).quotient
    }

    /// The clock of the kernel's ticks, asked for in nanoseconds. Not
    /// `mach_absolute_time`: Apple has an app give a reason for that call.
    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    // MARK: Sending

    func send(_ packet: [UInt8]) -> (hasLeft: Bool, isOver: Bool) {
        state.withLock { state in
            guard let descriptor = state.descriptor, state.end == nil else { return (false, true) }
            // Twice: what an earlier packet met is told to the next call,
            // and that one's own packet stays here (21.5).
            var code: Int32 = 0
            for _ in 0..<2 {
                if Darwin.send(descriptor, packet, packet.count, 0) == packet.count {
                    state.counts.sent += 1
                    state.refused = nil
                    return (true, false)
                }
                code = errno
                guard Self.isPassing(code) else {
                    state.end = .socketTaken(code)
                    return (false, true)
                }
                state.counts.passingErrors += 1
            }
            state.counts.unsent += 1
            let now = Self.now()
            let before = state.refused ?? (now, 0)
            let wait = before.wait + min(now - before.at, limits.unattendedGap)
            state.refused = (now, wait)
            // Once the Mac was heard, this is a gap in the network, and the
            // receiver knows what to make of it.
            if state.counts.packets == 0, wait >= limits.flowRefusedWait { state.end = .refused(code) }
            return (false, state.end != nil)
        }
    }

    // MARK: Errors

    /// Whether a connected UDP socket says this in passing (21.5). Every
    /// other error means that the socket is of no more use.
    private static func isPassing(_ code: Int32) -> Bool {
        switch code {
        case EAGAIN, EINTR, ENOBUFS, ENOMEM,
             ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, EADDRNOTAVAIL, EMSGSIZE, ENOPROTOOPT,
             EPERM, EACCES:
            true
        default:
            false
        }
    }
}
