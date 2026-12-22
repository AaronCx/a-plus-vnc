import Foundation
import RemoteCore
import Synchronization
import XCTest
@testable import PlusRFB

/// A host that loses the requests which reach it while it writes an update,
/// as a Mac did behind a link slower than its pictures (docs/protocol/rfb.md
/// 18.9): the whole client, both lanes, against a script that does the same.
final class EngineMacRequestsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // What a frozen picture does not bring is waited for in vain. One
        // such wait says enough.
        continueAfterFailure = false
    }

    private static let width = 12, height = 10

    private static func handshake(_ greeting: [UInt8]) -> [UInt8] {
        ServerBytes.handshake(width: width, height: height, greeting: greeting)
    }

    /// Every update is the whole screen in a colour of its own, as a moving
    /// picture makes them.
    private static func moving(until last: Int) -> ScriptedStream.Answer {
        { number, _ in number <= last ? ServerBytes.wholeUpdate(number, width: width, height: height) : nil }
    }

    @MainActor
    private static func requests(_ run: EngineRun) -> [ClientWrites.Request] {
        ClientWrites(run.stream.written, after: ServerBytes.clientHandshake.count).requests
    }

    @MainActor
    func testAMacIsAskedWhenItsUpdateHasBeenReadAndThePictureGoesOn() {
        // Whichever way the stream is cut, an update that is still being
        // written when its header is read must not cost the request.
        let updates = 40
        for chunking in EngineRun.fourWays {
            let run = EngineRun([.send(Self.handshake(ServerBytes.version889)),
                                 .answer(.losesRequestsWhileWriting, skipping: ServerBytes.clientHandshake.count,
                                         Self.moving(until: updates)), .quiet],
                                chunking: chunking, options: SteppingClock.options()).connected()
            // A busy machine under the thread sanitizer took more than 5
            // seconds for a byte at a time.
            XCTAssertTrue(run.wait(seconds: 60) { run.sink.endCount >= updates },
                          "\(chunking): the picture froze after \(run.sink.endCount) of \(updates) updates; the host lost "
                              + "\(run.stream.requestsLost) of \(Self.requests(run).count) requests")
            run.settle()
            XCTAssertEqual(run.stream.requestsLost, 0, "\(chunking)")
            XCTAssertEqual(run.stream.answered, [true] + [Bool](repeating: false, count: updates - 1), "\(chunking)")
            XCTAssertEqual(Self.requests(run).count, updates + 1, "\(chunking)")
        }
    }

    @MainActor
    func testAHostThatLosesARequestIsAskedAgainWhenItFallsSilent() {
        // The same host behind a greeting that says nothing of a Mac: the
        // request leaves at the header and is lost.
        let updates = 4
        var options = RFBOptions.standard
        // Without the ceiling, which could hold a request back until the
        // update is through.
        options.limits.requestsPerSecond = 0
        options.limits.silenceMilliseconds = 20
        let run = EngineRun([.send(Self.handshake(ServerBytes.version38)),
                             .answer(.losesRequestsWhileWriting, skipping: ServerBytes.clientHandshake.count,
                                     Self.moving(until: updates)), .quiet],
                            chunking: .pieces(Array(repeating: 100, count: 100)), options: options).connected()
        XCTAssertTrue(run.wait { run.sink.endCount >= updates },
                      "the picture froze after \(run.sink.endCount) of \(updates) updates; the host lost "
                          + "\(run.stream.requestsLost) of \(Self.requests(run).count) requests")
        XCTAssertGreaterThan(run.stream.requestsLost, 0)
    }

    @MainActor
    func testARequestForEverythingThatIsLostGoesOutAgain() {
        // The host reads nothing of the client's first piece but the format
        // and the list: the request for everything in it is lost.
        var options = RFBOptions.standard
        options.limits.silenceMilliseconds = 5
        options.limits.pictureSilenceMilliseconds = 20
        let list = ClientMessage.setEncodings(PlusRFBConfiguration.Quality.sharp.preset.encodings)?.count ?? 0
        let firstPiece = ServerBytes.clientHandshake.count + RFBNumbers.MessageLength.setPixelFormat + list
            + RFBNumbers.MessageLength.framebufferUpdateRequest
        for greeting in [ServerBytes.version889, ServerBytes.version38] {
            let run = EngineRun([.send(Self.handshake(greeting)),
                                 .answer(.keepsTheLatest, skipping: firstPiece, Self.moving(until: 2)), .quiet],
                                options: options).connected()
            XCTAssertTrue(run.wait { run.sink.endCount >= 2 },
                          "no picture came; the client wrote \(Self.requests(run))")
            XCTAssertEqual(run.stream.answered.first, true)
        }
    }

    @MainActor
    func testTheNetIsThereWhenTheHostDidNotWaitForThePassword() {
        // All of the handshake is there before the person has answered, and
        // the host loses the first request for everything. No byte arrives
        // after the answer that could start the net.
        var options = RFBOptions.standard
        options.limits.silenceMilliseconds = 5
        options.limits.pictureSilenceMilliseconds = 20
        let list = ClientMessage.setEncodings(PlusRFBConfiguration.Quality.sharp.preset.encodings)?.count ?? 0
        let firstPiece = ServerBytes.clientHandshake.count + ServerBytes.challenge.count
            + RFBNumbers.MessageLength.setPixelFormat + list + RFBNumbers.MessageLength.framebufferUpdateRequest
        let run = EngineRun([.send(ServerBytes.passwordHandshake(width: Self.width, height: Self.height)),
                             .answer(.keepsTheLatest, skipping: firstPiece, Self.moving(until: 2)), .quiet],
                            options: options, answer: .later).connected()
        XCTAssertTrue(run.wait { run.delegate.openRequest != nil })
        run.settleLink()
        run.delegate.complete(with: .password("plusrfb"))
        XCTAssertTrue(run.wait { run.sink.endCount >= 2 }, "no picture came")
        XCTAssertEqual(run.stream.answered.first, true)
    }

    @MainActor
    func testTheWaitForASilentHostDoesNotHoldUpTheNextRequest() {
        // A host that answers at once has every request after the first held
        // back by the ceiling of 120 a second, and a wake-up a hundredth of
        // a second away sends it. The one for a silent host is armed all the
        // time, here for later than the test waits. The clock runs away from
        // the timers by a microsecond each time it is read, so that each
        // wake-up asked for again comes a little sooner than the one before.
        let updates = 60
        let reads = Atomic<UInt64>(0)
        var options = RFBOptions.standard
        options.clock = { DispatchTime.now().uptimeNanoseconds + reads.add(1_000, ordering: .relaxed).newValue }
        options.limits.silenceMilliseconds = 30_000
        for greeting in [ServerBytes.version889, ServerBytes.version38] {
            let run = EngineRun([.send(Self.handshake(greeting)),
                                 .answer(.merges, skipping: ServerBytes.clientHandshake.count, Self.moving(until: updates)),
                                 .quiet], options: options).connected()
            XCTAssertTrue(run.wait { run.sink.endCount >= updates },
                          "\(run.sink.endCount) of \(updates) updates in 20 seconds")
            run.settle()
            // The long one, the short one, and few besides.
            let armed = run.ofLink { $0.wakeUps.count } ?? 0
            XCTAssertGreaterThanOrEqual(armed, 1)
            XCTAssertLessThanOrEqual(armed, 5)
        }
    }

    @MainActor
    func testAnotherHostIsStillAskedAtTheHeaderAndAMacAtTheLastByte() {
        // The second update stops one byte before its end.
        let second = ServerBytes.wholeUpdate(2, width: Self.width, height: Self.height)
        for (greeting, atTheHeader) in [(ServerBytes.version38, true), (ServerBytes.version889, false)] {
            let run = EngineRun([.send(Self.handshake(greeting) + ServerBytes.wholeUpdate(1, width: Self.width, height: Self.height)),
                                 .send(Array(second.dropLast())), .held, .send(Array(second.suffix(1))), .quiet],
                                options: SteppingClock.options()).connected()
            XCTAssertTrue(run.wait { run.sink.endCount == 1 && run.stream.hasOutstandingReceive })
            run.settle()
            XCTAssertEqual(Self.requests(run).map { $0.incremental }, atTheHeader ? [false, true, true] : [false, true])
            run.stream.release()
            XCTAssertTrue(run.wait { run.sink.endCount == 2 })
            run.settle()
            XCTAssertEqual(Self.requests(run).map { $0.incremental }, [false, true, true])
        }
    }

    @MainActor
    func testAKeyOnAStillScreenTakesTheRequestAlong() {
        let time = Atomic<UInt64>(1)
        var options = RFBOptions.standard
        options.clock = { time.load(ordering: .relaxed) }
        options.limits.requestsPerSecond = 0
        let run = EngineRun([.send(Self.handshake(ServerBytes.version889) + ServerBytes.wholeUpdate(1, width: Self.width, height: Self.height)),
                             .quiet], options: options).connected()
        XCTAssertTrue(run.wait { run.sink.endCount == 1 && run.delegate.states.contains(.connected) })
        time.store(20_000_000_000, ordering: .relaxed)
        run.settle()
        let request = hex("03 01 00 00 00 00 00 0c 00 0a")
        run.backend?.key(.escape, down: true)
        run.settle()
        // Before the key and in one piece with it.
        XCTAssertEqual(run.stream.writes.last, request + hex("04 01 00 00 00 00 ff 1b"))
        // The release, a moment later, goes alone.
        run.backend?.key(.escape, down: false)
        run.settle()
        XCTAssertEqual(run.stream.writes.last, hex("04 00 00 00 00 00 ff 1b"))
    }

    @MainActor
    func testNothingIsAskedAfterTheEnd() {
        var options = RFBOptions.standard
        options.limits.silenceMilliseconds = 5
        options.limits.silenceMillisecondsMaximum = 5
        let run = EngineRun([.send(Self.handshake(ServerBytes.version889) + ServerBytes.wholeUpdate(1, width: Self.width, height: Self.height)),
                             .quiet], options: options).connected()
        // A still screen: the start's request, the one after its picture,
        // and then the same again and again.
        XCTAssertTrue(run.wait { Self.requests(run).count >= 5 })
        XCTAssertEqual(Self.requests(run).filter { !$0.incremental }.count, 1)
        run.backend?.disconnect()
        XCTAssertTrue(run.waitForEnd())
        let written = run.stream.written.count
        run.turn(seconds: 0.1)
        XCTAssertEqual(run.stream.written.count, written)
        XCTAssertEqual(run.stream.sendsAfterTheEnd, 0)
    }
}
