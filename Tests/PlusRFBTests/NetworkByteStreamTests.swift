import Network
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// A server of the test's own on loopback, on a port the system picks. It
/// accepts connections and does one thing with each.
private final class LoopbackServer: Sendable {
    enum Behaviour: Sendable {
        /// Sends these bytes and closes its side.
        case sendThenClose([UInt8])
        /// Sends back whatever it receives.
        case echo
        /// Accepts and says nothing.
        case silent
        /// Answers what it receives with these pieces, one each time.
        case answer([[UInt8]])
    }

    /// The connections accepted so far, kept so that `stop` can close them.
    private final class Accepted: Sendable {
        let connections = Mutex<[NWConnection]>([])
    }

    let port: Int
    private let listener: NWListener
    private let accepted: Accepted

    /// `anyAddress`: at every address of the loopback, IPv6's too.
    init?(_ behaviour: Behaviour, anyAddress: Bool = false) {
        let parameters = NWParameters.tcp
        if anyAddress {
            parameters.requiredInterfaceType = .loopback
        } else {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        }
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else { return nil }

        let queue = DispatchQueue(label: "plusrfb.test.server")
        let accepted = Accepted()
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            accepted.connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            switch behaviour {
            case .sendThenClose(let bytes):
                // The final message closes the sending side once it is out.
                connection.send(content: Data(bytes), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in })
            case .echo:
                LoopbackServer.echo(on: connection)
            case .silent:
                break
            case .answer(let pieces):
                LoopbackServer.answer(pieces[...], on: connection)
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, let port = listener.port?.rawValue else {
            listener.cancel()
            return nil
        }
        self.port = Int(port)
        self.listener = listener
        self.accepted = accepted
    }

    private static func echo(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                connection.send(content: data, completion: .contentProcessed { _ in })
            }
            if error == nil, !isComplete { echo(on: connection) }
        }
    }

    private static func answer(_ pieces: ArraySlice<[UInt8]>, on connection: NWConnection) {
        guard let next = pieces.first else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
            guard data?.isEmpty == false else { return }
            connection.send(content: Data(next), completion: .contentProcessed { _ in })
            answer(pieces.dropFirst(), on: connection)
        }
    }

    func stop() {
        listener.cancel()
        for connection in accepted.connections.withLock({ $0 }) { connection.cancel() }
    }
}

/// A host on loopback that sends all the time, as a Mac with automatic
/// updates does, and reads. Plain sockets, not the system's network stack:
/// that one reports a reset as an end like any other, and what a host's own
/// `read` says is the point here. One connection.
private final class SendingHost: Sendable {
    let port: Int
    private let listener: Int32
    private let goesOn: Bool
    private let resets: Bool
    private let bytes = Mutex<[UInt8]>([])
    private let end = Mutex<String?>(nil)
    private let failure = Mutex<String?>(nil)

    /// What the client sent, in order.
    var received: [UInt8] { bytes.withLock { $0 } }
    /// How the client's side ended: "in order" for the end of the stream,
    /// else the system's error.
    var clientsEnd: String? { end.withLock { $0 } }
    /// The error that ended the host's sending.
    var sendFailure: String? { failure.withLock { $0 } }

    /// `goesOn`: sends on after the client's side has ended, and never ends
    /// its own. `resets`: takes the connection and resets it at once, with
    /// nothing sent.
    init?(goesOn: Bool = false, resets: Bool = false) {
        self.goesOn = goesOn
        self.resets = resets
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listener = self.listener
        let isBound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        guard isBound else { return nil }
        Thread.detachNewThread { self.serve() }
    }

    func stop() { close(listener) }

    private func serve() {
        let connection = accept(listener, nil, nil)
        guard connection >= 0 else { return }
        if resets {
            // No time to linger: the close becomes a reset.
            var atOnce = linger(l_onoff: 1, l_linger: 0)
            setsockopt(connection, SOL_SOCKET, SO_LINGER, &atOnce, socklen_t(MemoryLayout<linger>.size))
            close(connection)
            return
        }
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let sender = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let piece = [UInt8](repeating: 0, count: 16_384)
            while self.goesOn || self.clientsEnd == nil {
                if write(connection, piece, piece.count) < 0 {
                    let text = String(cString: strerror(errno))
                    self.failure.withLock { $0 = text }
                    break
                }
                usleep(2_000)
            }
            sender.signal()
        }
        var piece = [UInt8](repeating: 0, count: 65_536)
        var count = read(connection, &piece, piece.count)
        while count > 0 {
            bytes.withLock { $0 += piece[..<count] }
            count = read(connection, &piece, piece.count)
        }
        let text = count == 0 ? "in order" : String(cString: strerror(errno))
        end.withLock { $0 = text }
        sender.wait()
        close(connection)
    }
}

/// `NetworkByteStream` against a listener of this test's own on loopback:
/// with the live tests and the Mac the live login tests play (`FakeMac`),
/// the places where the package's tests open a socket.
final class NetworkByteStreamTests: XCTestCase {
    private let loopback = "127.0.0.1"

    private func keepReading(_ stream: NetworkByteStream, maximumLength: Int) -> @Sendable (RemoteByteStreamEvent) -> Void {
        { [weak stream] event in
            switch event {
            case .ready, .bytes: stream?.receive(maximumLength: maximumLength)
            case .sent, .ended: break
            }
        }
    }

    // MARK: Settings

    func testTheTCPSettings() {
        // rfb.md 19, rows 33 and 35.
        let tcp = NetworkByteStream.tcpOptions(limits: .standard)
        XCTAssertTrue(tcp.noDelay)
        XCTAssertEqual(tcp.connectionTimeout, 15)
        XCTAssertTrue(tcp.enableKeepalive)
        XCTAssertEqual(tcp.keepaliveIdle, 30)
        XCTAssertEqual(tcp.keepaliveInterval, 5)
        XCTAssertEqual(tcp.keepaliveCount, 3)

        // They follow the limits a connection is given.
        var limits = RFBLimits.standard
        limits.connectSeconds = 3
        limits.keepAliveIdleSeconds = 7
        limits.keepAliveIntervalSeconds = 2
        limits.keepAliveProbes = 4
        let lowered = NetworkByteStream.tcpOptions(limits: limits)
        XCTAssertEqual(lowered.connectionTimeout, 3)
        XCTAssertEqual(lowered.keepaliveIdle, 7)
        XCTAssertEqual(lowered.keepaliveInterval, 2)
        XCTAssertEqual(lowered.keepaliveCount, 4)
    }

    func testAPortThatIsNotAPortNumberMakesNoStream() {
        for port in [0, -1, 65_536, Int.max, Int.min] {
            XCTAssertNil(NetworkByteStream(host: loopback, port: port), "\(port)")
        }
        XCTAssertNotNil(NetworkByteStream(host: loopback, port: 1))
        XCTAssertNotNil(NetworkByteStream(host: loopback, port: 65_535))
    }

    // MARK: The client over a real connection

    @MainActor
    func testTheClientOverTheSystemsTCP() throws {
        // Through the public initialiser, the one way an app has: a host
        // that sends a whole session and closes, and then a port where
        // nobody listens.
        let server = try XCTUnwrap(LoopbackServer(.sendThenClose(
            ServerBytes.handshake(width: 4, height: 4) + ServerBytes.wholeUpdate(1, width: 4, height: 4))))
        defer { server.stop() }
        // The backend is held until the last frame has been looked at: one
        // that is let go stops its decoder.
        func play(port: Int) -> (RecordingDelegate, RecordingSink, PlusRFBBackend) {
            let backend = PlusRFBBackend(configuration: PlusRFBConfiguration(host: loopback, port: port, quality: .sharp))
            let delegate = RecordingDelegate()
            let sink = RecordingSink()
            backend.delegate = delegate
            backend.frameSink = sink
            backend.connect()
            let deadline = Date().addingTimeInterval(20)
            while !delegate.hasEnded, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            return (delegate, sink, backend)
        }
        let (delegate, sink, backend) = play(port: server.port)
        XCTAssertEqual(delegate.events, [
            .state(.connecting), .size(width: 4, height: 4), .state(.connected), .state(.disconnected(nil)),
        ])
        let deadline = Date().addingTimeInterval(20)
        while sink.endCount < 1, Date() < deadline { usleep(1_000) }
        XCTAssertEqual(sink.picturesAtEnd, [[UInt32](repeating: ServerBytes.colour(ofUpdate: 1), count: 16)])
        XCTAssertNil(backend.link, "the connection is over")

        let (refused, _, _) = play(port: 1)
        XCTAssertEqual(refused.events, [
            .state(.connecting),
            .state(.disconnected(RemoteBackendError(.connection, message: "Nothing is listening at 127.0.0.1, port 1."))),
        ])
    }

    // MARK: The path (ard.md 21.5)

    private func path(of stream: NetworkByteStream) -> RemoteStreamPath? {
        XCTAssertNil(stream.path, "nothing is known before the start")
        let recorder = StreamRecorder()
        recorder.start(stream)
        XCTAssertTrue(recorder.waitUntil { !$0.events.isEmpty })
        XCTAssertEqual(recorder.events, [.ready])
        wait { stream.path != nil }
        defer { stream.cancel() }
        return stream.path
    }

    /// Whatever the owner called the host, the path has the numeric address
    /// that was reached.
    func testThePathNamesTheAddressReached() throws {
        let server = try XCTUnwrap(LoopbackServer(.silent, anyAddress: true))
        defer { server.stop() }
        let ipv4 = try XCTUnwrap(RemoteAddress(bytes: [127, 0, 0, 1]))
        let ipv6 = try XCTUnwrap(RemoteAddress(bytes: [UInt8](repeating: 0, count: 15) + [1]))
        let link = try XCTUnwrap(RemoteAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1],
                                               scope: if_nametoindex("lo0")))
        for (host, address) in [(loopback, ipv4), ("::ffff:127.0.0.1", ipv4), ("::1", ipv6), ("fe80::1%lo0", link)] {
            let found = try XCTUnwrap(path(of: XCTUnwrap(NetworkByteStream(host: host, port: server.port))), host)
            XCTAssertEqual(found, RemoteStreamPath(address: address, ownAddress: address), host)
            XCTAssertFalse(found.isDirect(), host)
            XCTAssertTrue(found.isDirect(loopbackCounts: true), host)
        }
        // By name. Which of the two the system takes is its business.
        let named = try XCTUnwrap(path(of: XCTUnwrap(NetworkByteStream(host: "localhost", port: server.port))))
        XCTAssertTrue([ipv4, ipv6].contains(named.address))
    }

    /// Through a proxy the address reached is the proxy's, and says nothing
    /// about where UDP to the host would have to go.
    func testAPathThroughAProxyIsNotDirect() throws {
        // A SOCKS proxy that says yes to everything: no login, then
        // "connected", and then nothing more.
        let proxy = try XCTUnwrap(LoopbackServer(.answer([[5, 0], [5, 0, 0, 1, 127, 0, 0, 1, 0, 9]])))
        defer { proxy.stop() }
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(proxy.port)))
        let context = NWParameters.PrivacyContext(description: "plusrfb.tests")
        context.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: port))]
        let parameters = NWParameters.tcp
        parameters.setPrivacyContext(context)
        // An address for documentation: nobody is there, and nobody is asked.
        let stream = try XCTUnwrap(NetworkByteStream(host: "192.0.2.7", port: 5_999, limits: .standard,
                                                     parameters: parameters))
        let found = try XCTUnwrap(path(of: stream))
        XCTAssertTrue(found.usesProxy)
        XCTAssertFalse(found.isDirect())
        XCTAssertFalse(found.isDirect(loopbackCounts: true))
    }

    func testWhenAPathIsDirect() throws {
        let mac = try XCTUnwrap(RemoteAddress(bytes: [192, 0, 2, 1]))
        let own = try XCTUnwrap(RemoteAddress(bytes: [192, 0, 2, 2]))
        XCTAssertTrue(RemoteStreamPath(address: mac, ownAddress: own).isDirect())
        XCTAssertFalse(RemoteStreamPath(address: mac, ownAddress: own, usesProxy: true).isDirect())
        // This device, by an address of its own.
        XCTAssertFalse(RemoteStreamPath(address: own, ownAddress: own).isDirect())
        // The whole block 127 is the loopback.
        let forward = try XCTUnwrap(RemoteAddress(bytes: [127, 0, 0, 2]))
        XCTAssertFalse(RemoteStreamPath(address: forward, ownAddress: own).isDirect())
        // The same address on another link is another device.
        let link = [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1]
        let here = try XCTUnwrap(RemoteAddress(bytes: link, scope: 4))
        let there = try XCTUnwrap(RemoteAddress(bytes: link, scope: 5))
        XCTAssertTrue(RemoteStreamPath(address: here, ownAddress: there).isDirect())
        for count in [0, 3, 5, 15, 17] {
            XCTAssertNil(RemoteAddress(bytes: [UInt8](repeating: 1, count: count)))
        }
        XCTAssertNil(ScriptedStream([]).path, "a stream that is no network connection says nothing")
    }

    // MARK: Reading

    func testPiecesArriveAndThenTheEnd() throws {
        let total = 3 << 20
        let sent = (0..<total).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ $0 >> 9) }
        let server = try XCTUnwrap(LoopbackServer(.sendThenClose(sent)))
        defer { server.stop() }

        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        let recorder = StreamRecorder()
        recorder.start(stream, react: keepReading(stream, maximumLength: 262_144))
        XCTAssertTrue(recorder.waitForEnd())
        recorder.settle()

        XCTAssertEqual(recorder.events.first, .ready)
        XCTAssertEqual(recorder.ends, [.closedByPeer])
        XCTAssertEqual(recorder.events.last, .ended(.closedByPeer))
        XCTAssertEqual(recorder.eventsOffQueue, 0)
        // Every byte, in order, in pieces no longer than was asked for and
        // never empty.
        XCTAssertEqual(recorder.bytes.count, total)
        XCTAssertTrue(recorder.bytes == sent)
        let pieces = recorder.pieces
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertLessThanOrEqual(pieces.max() ?? 0, 262_144)
        XCTAssertGreaterThanOrEqual(pieces.min() ?? 0, 1)
    }

    func testASmallMaximumIsHonoured() throws {
        let sent = (0..<1_000).map { UInt8(truncatingIfNeeded: $0) }
        let server = try XCTUnwrap(LoopbackServer(.sendThenClose(sent)))
        defer { server.stop() }

        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        let recorder = StreamRecorder()
        recorder.start(stream, react: keepReading(stream, maximumLength: 7))
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.bytes, sent)
        XCTAssertLessThanOrEqual(recorder.pieces.max() ?? 0, 7)
        XCTAssertEqual(recorder.ends, [.closedByPeer])
    }

    func testNothingArrivesUntilItIsAskedFor() throws {
        let server = try XCTUnwrap(LoopbackServer(.sendThenClose([1, 2, 3, 4])))
        defer { server.stop() }

        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        let recorder = StreamRecorder()
        let isReady = DispatchSemaphore(value: 0)
        recorder.start(stream) { event in
            if case .ready = event { isReady.signal() }
        }
        XCTAssertEqual(isReady.wait(timeout: .now() + 20), .success)
        // The server has sent and closed, and the client has asked for
        // nothing: no bytes, and no end either.
        let quiet = expectation(description: "nothing arrives unasked")
        quiet.isInverted = true
        wait(for: [quiet], timeout: 0.3)
        recorder.settle()
        XCTAssertEqual(recorder.events, [.ready])

        stream.receive(maximumLength: 2)
        XCTAssertTrue(recorder.waitUntil { $0.bytes.count == 2 })
        XCTAssertEqual(recorder.bytes, [1, 2])
        stream.receive(maximumLength: 100)
        XCTAssertTrue(recorder.waitUntil { $0.bytes.count == 4 })
        XCTAssertEqual(recorder.bytes, [1, 2, 3, 4])
        stream.receive(maximumLength: 100)
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.ends, [.closedByPeer])
    }

    // MARK: Writing

    func testWhatIsSentArrivesAndIsReported() throws {
        let server = try XCTUnwrap(LoopbackServer(.echo))
        defer { server.stop() }

        let message = (0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 17) }
        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        let recorder = StreamRecorder()
        recorder.start(stream) { [weak stream, message] event in
            switch event {
            case .ready:
                // Two writes, in order.
                stream?.send(Data(message[..<10]))
                stream?.send(Data(message[10...]))
                stream?.receive(maximumLength: 65_536)
            case .bytes:
                stream?.receive(maximumLength: 65_536)
            case .sent, .ended:
                break
            }
        }
        XCTAssertTrue(recorder.waitUntil { $0.bytes.count == message.count && $0.sent == message.count })
        XCTAssertEqual(recorder.bytes, message)
        XCTAssertEqual(recorder.sent, message.count)
        XCTAssertEqual(recorder.eventsOffQueue, 0)

        stream.cancel()
        XCTAssertTrue(recorder.waitForEnd())
        XCTAssertEqual(recorder.ends, [.cancelled])
    }

    // MARK: Ends

    func testARefusedPortFailsAtOnce() throws {
        // Nothing listens on port 1 of loopback.
        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: 1))
        let recorder = StreamRecorder()
        let began = Date()
        recorder.start(stream)
        // Far inside the 15 seconds a connection attempt may take.
        XCTAssertTrue(recorder.waitForEnd(seconds: 10))
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        recorder.settle()

        XCTAssertEqual(recorder.events.count, 1)
        guard case .ended(.refused(let reason))? = recorder.events.first else {
            return XCTFail("ended as \(recorder.events)")
        }
        XCTAssertEqual(reason, "Connection refused")
        XCTAssertEqual(recorder.eventsOffQueue, 0)
    }

    func testCancelEndsOnceWhateverWasOutstanding() throws {
        let server = try XCTUnwrap(LoopbackServer(.silent))
        defer { server.stop() }

        // With a receive waiting.
        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        let recorder = StreamRecorder()
        let isReady = DispatchSemaphore(value: 0)
        recorder.start(stream) { [weak stream] event in
            if case .ready = event {
                stream?.receive(maximumLength: 100)
                isReady.signal()
            }
        }
        XCTAssertEqual(isReady.wait(timeout: .now() + 20), .success)
        stream.cancel()
        stream.cancel()
        XCTAssertTrue(recorder.waitForEnd())
        // Late completions of the cancelled connection change nothing.
        stream.receive(maximumLength: 100)
        stream.send(Data([1]))
        let late = expectation(description: "nothing after the end")
        late.isInverted = true
        wait(for: [late], timeout: 0.3)
        recorder.settle()
        XCTAssertEqual(recorder.events, [.ready, .ended(.cancelled)])

        // Before it was started.
        let early = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        early.cancel()
        let second = StreamRecorder()
        second.start(early)
        XCTAssertTrue(second.waitForEnd())
        second.settle()
        XCTAssertEqual(second.events, [.ended(.cancelled)])

        // A second start does nothing.
        second.start(early)
        second.settle()
        XCTAssertEqual(second.events, [.ended(.cancelled)])
    }

    /// Starts a stream to the host, reads some of what it sends, sends
    /// `last` and cancels at once. The stream is then let go of, as a link
    /// that has ended lets go of it. With `behind`, the client has stopped
    /// reading a while before, as it does when its decoder is behind, so
    /// that bytes of the host's wait unread.
    private func cancelWhileSending(_ host: SendingHost, last: [UInt8], behind: Bool = false) throws -> StreamRecorder {
        let recorder = StreamRecorder()
        var stream = NetworkByteStream(host: loopback, port: host.port)
        let pieces = Mutex(0)
        recorder.start(try XCTUnwrap(stream)) { [weak stream] event in
            switch event {
            case .ready, .bytes:
                let read = pieces.withLock { count -> Int in
                    count += 1
                    return count
                }
                if !behind || read <= 8 { stream?.receive(maximumLength: 16_384) }
            case .sent, .ended:
                break
            }
        }
        XCTAssertTrue(recorder.waitUntil { $0.bytes.count > 50_000 })
        if behind { usleep(50_000) }
        stream?.send(Data(last))
        stream?.cancel()
        XCTAssertTrue(recorder.waitForEnd())
        stream = nil
        return recorder
    }

    private func wait(until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { usleep(2_000) }
    }

    /// rfb.md 19, row 36: the host reads everything the client sent and
    /// then the end of the stream, not a reset.
    func testAHostThatIsSendingSeesTheEndInOrder() throws {
        for run in 0..<6 {
            let host = try XCTUnwrap(SendingHost(goesOn: false))
            defer { host.stop() }
            let recorder = try cancelWhileSending(host, last: [1, 2, 3], behind: run % 2 == 1)
            wait { host.clientsEnd != nil }
            XCTAssertEqual(host.clientsEnd, "in order", "run \(run)")
            XCTAssertEqual(host.received, [1, 2, 3], "run \(run)")
            XCTAssertNil(host.sendFailure, "run \(run)")
            recorder.settle()
            XCTAssertEqual(recorder.ends, [.cancelled])
            XCTAssertEqual(recorder.events.last, .ended(.cancelled))
        }
    }

    /// The same row: a host that never ends its own side cannot keep the
    /// connection, nor the owner, who hears the end at once.
    func testAHostThatGoesOnSendingIsCutOff() throws {
        let host = try XCTUnwrap(SendingHost(goesOn: true))
        defer { host.stop() }
        let recorder = try cancelWhileSending(host, last: [1])
        XCTAssertNil(host.sendFailure, "the end was reported while the host could still send")
        wait { host.sendFailure != nil }
        XCTAssertEqual(host.clientsEnd, "in order")
        XCTAssertNotNil(host.sendFailure)
        XCTAssertEqual(recorder.ends, [.cancelled])
    }

    /// ard.md 33.10: told apart from a close, a refusal and a network that
    /// broke.
    func testAPeerThatResetsAtOnce() throws {
        for run in 0..<20 {
            let host = try XCTUnwrap(SendingHost(resets: true))
            defer { host.stop() }
            let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: host.port))
            let recorder = StreamRecorder()
            recorder.start(stream, react: keepReading(stream, maximumLength: 100))
            XCTAssertTrue(recorder.waitForEnd())
            recorder.settle()
            // A busy system can report the reset before the stream was
            // ready; it is told as a reset all the same.
            XCTAssertEqual(recorder.events.filter { $0 != .ready }, [.ended(.reset("Connection reset by peer"))], "run \(run)")
        }
    }

    func testAPeerThatClosesAtOnce() throws {
        let server = try XCTUnwrap(LoopbackServer(.sendThenClose([])))
        defer { server.stop() }

        let stream = try XCTUnwrap(NetworkByteStream(host: loopback, port: server.port))
        let recorder = StreamRecorder()
        recorder.start(stream, react: keepReading(stream, maximumLength: 100))
        XCTAssertTrue(recorder.waitForEnd())
        recorder.settle()
        // No empty piece: the end alone.
        XCTAssertEqual(recorder.events, [.ready, .ended(.closedByPeer)])
    }
}
