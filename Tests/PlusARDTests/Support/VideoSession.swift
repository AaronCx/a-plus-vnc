import Foundation
import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// A whole client with High Performance on, against fake Macs with media: a
/// new one for each connection it makes, or none where a test says that the
/// network has no way to it. The control stream runs in memory, or over TCP on
/// the loopback behind a `LoopbackMac`; the media always runs over real UDP
/// sockets on the loopback.
///
/// The waits are ten minutes long unless a test says otherwise, and the
/// decoder is a scripted one, so that a machine without one can run it.
@MainActor
final class VideoSession {
    /// What the backend's queues share with the test.
    final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [FakeMac] = []
        private var opened: [MediaReceiver] = []
        private var probes = 0
        private var tries = 0

        private func locked<R>(_ body: () -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var macs: [FakeMac] { locked { made } }
        var receivers: [MediaReceiver] { locked { opened } }
        /// How often the decoder was asked for.
        var questions: Int { locked { probes } }
        /// The connections that were begun, to a Mac or to nowhere.
        var connections: Int { locked { tries } }

        /// The number of the next one, from 0.
        func next() -> Int {
            locked {
                defer { tries += 1 }
                return tries
            }
        }

        func add(_ mac: FakeMac) { locked { made.append(mac) } }

        func add(_ receiver: MediaReceiver) {
            locked { opened.append(receiver) }
            macs.last?.media?.opened(receiver)
        }

        func asked() { locked { probes += 1 } }
    }

    private static var made = 0

    let shared = Shared()
    let screen: ScreenRecorder
    let watcher = Watcher()
    let backend: PlusARDBackend
    let decoder = ScriptedDecoder()

    /// `habits`: what the Mac of each connection does with offers, the last
    /// one again when they run out. `proposals`: nil for a client that makes
    /// its own, with `propose`. `prepare`: anything else about that Mac, with
    /// its number from 0. `makeMac`: the Mac itself, for one that is not as it
    /// should be. `noWay`: how the connection of this number, counted from 0
    /// with those that reach no Mac, ends before it has begun.
    init(_ habits: MediaPlay.Habits..., limits: ARDLimits = .patient, screen: ScreenRecorder = ScreenRecorder(),
         path: RemoteStreamPath? = LoopbackKind.ipv4.path, proposals: MediaProposals? = MediaPlay.proposals,
         propose: @escaping @Sendable () -> MediaProposals? = MediaTools().propose, isOn: Bool = true,
         displaySize: RemotePixelSize? = nil, films: [Int: Film] = MediaPlay.films,
         answer: DecoderProbe.Answer = .yes, make: DecoderMaker? = nil,
         makeSound: @escaping SoundDecoderMaker = SoundConverter.make,
         mode: PlusARDConfiguration.Mode = .automatic, options: RFBOptions = .patient,
         prepare: @escaping @Sendable (FakeMac, Int) -> Void = { _, _ in },
         makeMac: @escaping @Sendable (Int) -> FakeMac = { _ in FakeMac() },
         noWay: @escaping @Sendable (Int) -> RemoteByteStreamEnd? = { _ in nil }) {
        self.screen = screen
        // A host of its own: the rest behind a session counts for each.
        Self.made += 1
        var configuration = PlusARDConfiguration(host: "mac\(Self.made).example.invalid", mode: mode, highPerformance: isOn)
        configuration.mediaProposals = proposals
        configuration.displaySize = displaySize
        decoder.answer { ScriptedDecoder.pixels($0) }
        let shared = self.shared
        let tools = MediaTools(loopbackCounts: true, wantedPorts: PerChannel { _ in 0 },
                               macPorts: { shared.macs.last!.media!.ports }, probe: { told in
                                   shared.asked()
                                   told(answer)
                               }, makeDecoder: make ?? decoder.maker, makeSound: makeSound, opened: { shared.add($0) },
                               propose: propose)
        let all = habits.isEmpty ? [MediaPlay.Habits()] : habits
        backend = PlusARDBackend(configuration: configuration, options: options, limits: limits, mediaTools: tools) {
            if let end = noWay(shared.next()) { return DeadEnd(end) }
            let number = shared.macs.count
            let mac = makeMac(number)
            // 128 by 128 pixels.
            mac.points = (64, 64)
            mac.path = path
            mac.media = MediaPlay(all[min(number, all.count - 1)], films: films)
            prepare(mac, number)
            shared.add(mac)
            return mac
        }
        backend.delegate = watcher
        backend.statsSink = watcher.stats
        backend.frameSink = screen
    }

    var macs: [FakeMac] { shared.macs }
    var mac: FakeMac { macs.last! }
    /// The media side of the last Mac.
    var play: MediaPlay { mac.media! }
    var codes: [String] { watcher.stats.notes.map(\.code) }
    var isVideoOn: Bool { watcher.modes.last?.name == "High Performance" }
    var failure: RemoteSessionMode.VideoFailure? { watcher.modes.last?.videoFailure }

    /// Connects, and waits until `condition` holds.
    func connect(_ text: String = "", file: StaticString = #filePath, line: UInt = #line,
                 until condition: (VideoSession) -> Bool) {
        backend.connect()
        wait(text, file: file, line: line, until: condition)
    }

    /// Connects, and waits until video is on the screen and the owner knows.
    func connectWithVideo(file: StaticString = #filePath, line: UInt = #line) {
        connect("no video", file: file, line: line) { $0.isVideoOn && $0.screen.isShowingVideo }
    }

    func wait(_ text: String = "", file: StaticString = #filePath, line: UInt = #line,
              until condition: (VideoSession) -> Bool) {
        watcher.wait { condition(self) || watcher.end != nil }
        XCTAssertTrue(condition(self), text + " \(watcher.states) \(codes) \(screen.recorded.suffix(8))", file: file,
                      line: line)
    }

    /// Waits for `count` more pictures of video.
    func watch(_ count: Int = 5, file: StaticString = #filePath, line: UInt = #line) {
        let before = screen.videoCount
        wait("video stands still", file: file, line: line) { $0.screen.videoCount >= before + count }
    }

    /// Waits until the Mac has had a report on both flows, so packets of both
    /// have come here.
    func waitUntilTheMacHearsUs(file: StaticString = #filePath, line: UInt = #line) {
        wait("no report", file: file, line: line) { session in
            MediaChannel.allCases.allSatisfy { flow in session.play.fake.mac.heard.contains { $0.flow == flow } }
        }
    }

    /// Ends the session, and checks what holds for every one: the sink's
    /// contract, that the Mac has no complaint and has stopped its video by
    /// itself, and that no socket and no thread is left. `detaches`: more than
    /// one only where the connection that follows shows nothing of the last.
    func finish(detaches: Int = 1, file: StaticString = #filePath, line: UInt = #line) {
        backend.disconnect()
        watcher.wait { watcher.end != nil }
        let count = screen.recorded.count
        // As a real one does only when 1010 was on the client's list.
        watcher.wait(seconds: 20) { !macs.contains { $0.media?.isSending == true } }
        XCTAssertFalse(macs.contains { $0.media?.isSending == true }, "a Mac goes on sending", file: file, line: line)
        for mac in macs { mac.media?.stop() }
        XCTAssertEqual(screen.problems, [], file: file, line: line)
        XCTAssertEqual(macs.flatMap { $0.media?.problems ?? [] }, [], file: file, line: line)
        XCTAssertFalse(macs.contains { $0.media?.hasSeenAKeyTwice == true }, file: file, line: line)
        XCTAssertEqual(screen.recorded.filter { $0 == .detach }.count, screen.recorded.contains(.attach) ? detaches : 0,
                       file: file, line: line)
        XCTAssertEqual(screen.recorded.last, .detach, file: file, line: line)
        // The system may have given a port to one of the Macs since: then the
        // client had let go of it.
        let taken = macs.compactMap { $0.media?.ports }.flatMap { [$0.sound, $0.picture] }
        let ports = shared.receivers.flatMap { receiver in MediaChannel.allCases.map { receiver.localPort($0) } }
            .filter { !taken.contains($0) }
        for receiver in shared.receivers { receiver.queue.sync {} }
        watcher.wait(seconds: 20) { ports.allSatisfy { LoopbackSocket.descriptors(port: $0).isEmpty } }
        XCTAssertTrue(ports.allSatisfy { LoopbackSocket.descriptors(port: $0).isEmpty }, "a socket is still open",
                      file: file, line: line)
        XCTAssertEqual(screen.recorded.count, count, "a call after the end", file: file, line: line)
        for text in watcher.stats.notes.map(\.detail) + watcher.modes.map({ "\($0)" }) {
            XCTAssertFalse(text.contains("127.0.0.1"), "an address: \(text)", file: file, line: line)
        }
    }
}

/// A connection that ends before it has begun: the network has no way to the
/// Mac, or nothing listens there.
final class DeadEnd: RemoteByteStream, Sendable {
    let path: RemoteStreamPath? = nil
    private let end: RemoteByteStreamEnd

    init(_ end: RemoteByteStreamEnd) { self.end = end }

    func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (RemoteByteStreamEvent) -> Void) {
        let end = self.end
        queue.async { handler(.ended(end)) }
    }

    func receive(maximumLength: Int) {}
    func send(_ bytes: Data) {}
    func cancel() {}
}
