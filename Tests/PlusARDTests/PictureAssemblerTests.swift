import Foundation
import XCTest
@testable import PlusARD

/// Strips and pictures out of packets (docs/protocol/ard.md 23.3), one rule
/// at a time. Pictures are 16 ms apart here, and the packets of one come at
/// once.
final class PictureAssemblerTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000

    /// An assembler, the stream it is fed, and what came out, in words:
    /// `3.2` is the strip at place 2 of picture 3, with `k` for a key
    /// picture and `!` when something before it is missing; `3 whole`,
    /// `3 cut` and `3 broken` are the ends of pictures.
    private struct Run {
        var maker: VideoMaker
        var assembler: PictureAssembler
        var time: UInt64 = 1_000 * ms
        var words: [String] = []
        /// What the ends of the pictures say of lost places: `3: 02`, or only the
        /// picture when nothing is missing.
        var lost: [String] = []

        init(_ maker: VideoMaker = VideoMaker(), limits: ARDLimits = .standard) {
            self.maker = maker
            assembler = PictureAssembler(limits: limits)
        }

        mutating func take(_ events: [VideoEvent]) {
            for event in events {
                switch event {
                case .strip(let strip):
                    let mark = strip.units.last?.bytes ?? []
                    words.append("\(mark[3]).\(strip.place)" + (strip.isKey ? "k" : "") + (strip.followsLoss ? "!" : ""))
                case .pictureEnd(let end):
                    let picture = maker.picture(of: end.timeStamp).map(String.init) ?? "?"
                    XCTAssertTrue(!end.isWhole || end.leftOut.isEmpty)
                    lost.append(picture + (end.lost.map { ": " + $0.map(String.init).joined() } ?? ""))
                    let cut = end.leftOut.isEmpty ? "broken" : "cut " + end.leftOut.map(String.init).joined()
                    words.append("\(picture) \(end.isWhole ? "whole" : cut)")
                case .keyPictureNeeded(let loss):
                    words.append("\(loss)")
                }
            }
        }

        mutating func send(_ packets: [VideoMaker.Packet]) {
            for packet in packets { take(assembler.receive(packet.packet, at: time)) }
        }

        /// The next picture, and 16 ms go by. `lost`: strips of which no
        /// packet comes; `without`: strips that are not sent.
        mutating func picture(key: Bool = false, lost: Set<Int> = [], without: Set<Int> = []) {
            send(maker.picture(key: key, without: without).filter { !lost.contains($0.place) })
            pass(16)
        }

        mutating func pass(_ milliseconds: UInt64) {
            time += milliseconds * ms
            take(assembler.expire(at: time))
        }

        mutating func taken() -> [String] {
            defer { words = [] }
            return words
        }
    }

    /// Every picture in full, in words.
    private func whole(_ picture: Int, key: Bool = false) -> [String] {
        ["\(picture).0" + (key ? "k" : ""), "\(picture).1", "\(picture).2", "\(picture).3", "\(picture) whole"]
    }

    /// A run that has started and shows whole pictures: 0 and 1 are out.
    private func started(_ maker: VideoMaker = VideoMaker(), limits: ARDLimits = .standard) -> Run {
        var run = Run(maker, limits: limits)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(0, key: true) + whole(1))
        return run
    }

    // MARK: The start

    /// Strips go on as soon as each is whole, and the fourth ends the
    /// picture. Nobody has to ask for the first key picture, which comes by
    /// itself.
    func testTheStart() {
        var run = Run()
        XCTAssertFalse(run.assembler.needsKeyPicture)
        let first = run.maker.picture(key: true)
        run.send(Array(first.prefix(1)))
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.send(Array(first.dropFirst().dropLast()))
        XCTAssertEqual(run.taken(), ["0.0k", "0.1", "0.2"])
        run.send(Array(first.suffix(1)))
        XCTAssertEqual(run.taken(), ["0.3", "0 whole"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.send(run.maker.picture())
        XCTAssertEqual(run.taken(), whole(1))
        XCTAssertNil(run.assembler.deadline)
        XCTAssertEqual(run.assembler.bytesHeld, 0)
    }

    func testTheStripSaysWhatItIs() throws {
        var run = Run()
        let made = run.maker.picture(key: true)
        var strips: [VideoStrip] = []
        for (index, packet) in made.enumerated() {
            for case .strip(let strip) in run.assembler.receive(packet.packet, at: UInt64(index)) { strips.append(strip) }
        }
        XCTAssertEqual(strips.count, 4)
        for (strip, sent) in zip(strips, run.maker.strips) {
            XCTAssertEqual(strip.units.map(\.bytes), sent.units)
            XCTAssertEqual(strip.place, sent.place)
            XCTAssertEqual(strip.source, run.maker.sources[sent.place])
            XCTAssertEqual(strip.timeStamp, sent.timeStamp)
            XCTAssertEqual(strip.isKey, sent.place == 0)
            XCTAssertEqual(strip.firstArrival, UInt64(sent.packets.lowerBound))
            XCTAssertEqual(strip.lastArrival, UInt64(sent.packets.upperBound - 1))
        }
        XCTAssertEqual(strips[0].units.map(\.type), [32, 33, 34, 20])
        XCTAssertEqual(strips[3].units.map(\.type), [32, 33, 34, 1])
    }

    func testNothingLeavesBeforeAKeyPicture() {
        var run = Run()
        run.picture()
        XCTAssertEqual(run.taken(), [])
        XCTAssertFalse(run.assembler.needsKeyPicture, "its key strip may be late")
        // A second picture says that the stream did not begin with one.
        run.picture()
        XCTAssertEqual(run.taken(), ["noKeyPicture"], "once, not for each source")
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(2, key: true) + whole(3))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The same when the screen stands still behind the first picture.
    func testNoKeyPictureAndThenAStillScreen() {
        var run = Run()
        run.send(run.maker.picture())
        XCTAssertEqual(run.assembler.deadline, run.time + 200 * Self.ms)
        run.pass(200)
        XCTAssertEqual(run.taken(), ["noKeyPicture"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, 0x5000)
        XCTAssertNil(run.assembler.deadline)
        XCTAssertEqual(run.assembler.bytesHeld, 0)
    }

    /// The other strips of the first picture may be whole before the key
    /// strip is.
    func testTheKeyStripComesLast() {
        var run = Run()
        let packets = run.maker.picture(key: true)
        run.send(packets.filter { $0.place > 0 })
        XCTAssertEqual(run.taken(), [])
        run.send(packets.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), whole(0, key: true))
    }

    /// A strip of the first picture is broken before the key strip is whole:
    /// the start must not hide that.
    func testALossBeforeTheStartIsNotForgotten() {
        var run = Run()
        var packets = run.maker.picture(key: true)
        for at in packets.indices where packets[at].place == 2 && !packets[at].packet.header.marker {
            let header = packets[at].packet.header
            packets[at].packet = VideoMaker.packet([2, 1, 0, 1], marker: false, sequence: header.sequence,
                                                   timeStamp: header.timeStamp, source: header.source)
        }
        run.send(packets.filter { $0.place == 2 })
        XCTAssertEqual(run.taken(), ["refused(PlusARD.VideoUnitRefusal.empty)"])
        run.send(packets.filter { $0.place != 2 })
        XCTAssertEqual(run.taken(), ["0.0k", "0.1"])
        run.send(run.maker.picture())
        XCTAssertEqual(run.taken(), ["absent", "0.3!", "0 broken", "1.0!", "1.1!", "1.2!", "1.3!", "1 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// The other sources are pictures ahead when the key strip is whole.
    func testTheKeyStripComesVeryLate() {
        var run = Run()
        let key = run.maker.picture(key: true)
        run.send(key.filter { $0.place != 0 })
        let more = run.maker.picture() + run.maker.picture()
        run.send(more.filter { $0.place != 0 })
        run.words = []
        run.send(key.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), whole(0, key: true))
        run.send(more.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), whole(1) + whole(2))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The first packet of all, with the parameter sets, is lost: a decoder
    /// could not begin with the rest.
    func testTheFirstPacketOfAllIsLost() {
        var run = Run()
        run.send(Array(run.maker.picture(key: true, sizes: [[50], [50], [50], [50]]).dropFirst()))
        XCTAssertEqual(run.taken(), ["unfinished"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(1, key: true) + whole(2))
    }

    /// The whole last strip of the first picture is lost: four belong to it.
    func testAStripOfTheFirstPictureIsLost() {
        var run = Run()
        run.picture(key: true, lost: [3])
        XCTAssertEqual(run.taken(), ["0.0k", "0.1", "0.2"])
        run.picture()
        XCTAssertEqual(run.taken(), ["absent", "0 broken", "1.0!", "1.1!", "1.2!", "1.3!", "1 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(2, key: true) + whole(3))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The end of the first strip of all is lost, and the screen stands
    /// still until the loss is told. The strip that answers waits behind the
    /// old hole while the other three come: its source has just been heard,
    /// and is not one that has fallen silent.
    func testTheAnswerToALossInTheFirstPicture() throws {
        var run = Run()
        var first = run.maker.picture(key: true, sizes: [[400, 400], [40], [40], [40]])
        first.remove(at: try XCTUnwrap(first.lastIndex { $0.place == 0 }))
        run.send(first)
        run.pass(300)
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, run.maker.sources[0])
        _ = run.taken()

        run.picture(key: true)
        run.pass(100)
        XCTAssertEqual(run.taken().suffix(5), whole(1, key: true)[...])
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.picture()
        XCTAssertEqual(run.taken(), whole(2))
    }

    func testTheSourceToAsk() {
        var run = Run(VideoMaker(firstSource: 0xffff_fffe))
        XCTAssertNil(run.assembler.firstSource)
        let packets = run.maker.picture()
        run.send(packets.filter { $0.place == 2 })
        XCTAssertEqual(run.assembler.firstSource, 0)
        run.send(packets.filter { $0.place != 2 })
        XCTAssertEqual(run.assembler.firstSource, 0xffff_fffe)
    }

    // MARK: Parameter sets

    /// The packet with the parameter sets of a later key picture is lost.
    /// The decoder may have others, so only we can know: the key strip does
    /// not count, and another one is asked for.
    func testAKeyStripWithoutItsParameterSets() {
        var run = started()
        run.send(Array(run.maker.picture(key: true, sizes: [[50], [50], [50], [50]]).dropFirst()))
        run.pass(50)
        XCTAssertEqual(run.taken(), ["packets(1)", "2.1!", "2.2!", "2.3!", "2 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(3, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The other three strips have the same sets in front of them once more.
    /// Without those nothing is missing.
    func testAnotherStripOfAKeyPictureWithoutItsParameterSets() {
        var run = started()
        let packets = run.maker.picture(key: true, sizes: [[50], [50], [50], [50]])
        run.send(packets.enumerated().filter { $0.offset != 4 }.map(\.element))
        XCTAssertEqual(run.taken(), ["2.0k", "2.1"])
        run.pass(50)
        XCTAssertEqual(run.taken(), ["2.2", "2.3", "2 whole"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A key picture without parameter sets, and no packet is missing: then
    /// the Mac did not send any, and the decoder has some.
    func testAKeyPictureThatNeverHadParameterSets() {
        var run = started()
        let sent = run.maker.picture(key: true, sizes: [[50], [50], [50], [50]])
        // The same without the first packet of each, and the numbers in a
        // row.
        run.send(sent.filter { $0.packet.header.marker }.map {
            var packet = $0
            let header = packet.packet.header
            packet.packet = VideoMaker.packet(Array(packet.packet.bytes[packet.packet.content]), marker: true,
                                              sequence: header.sequence &- 1, timeStamp: header.timeStamp,
                                              source: header.source)
            return packet
        })
        XCTAssertEqual(run.taken(), whole(2, key: true))
    }

    /// Parameter sets with a marker of their own go with the unit behind
    /// them.
    func testParameterSetsThatTravelAlone() {
        var run = Run()
        run.send(run.maker.picture(key: true, setsAlone: true))
        XCTAssertEqual(run.taken(), whole(0, key: true))
    }

    // MARK: Order

    /// Strips leave by their places, whatever order they came in. That is
    /// the order of their decoding numbers.
    func testStripsOfAPictureInAnyOrder() {
        var run = started()
        for order in [[3, 2, 1, 0], [1, 0, 3, 2], [2, 3, 0, 1]] {
            let packets = run.maker.picture()
            for place in order { run.send(packets.filter { $0.place == place }) }
            run.pass(16)
        }
        XCTAssertEqual(run.taken(), whole(2) + whole(3) + whole(4))
    }

    /// The packets of two pictures mixed across the sources.
    func testTheNextPictureOvertakesInOtherSources() {
        var run = started()
        let second = run.maker.picture()
        let third = run.maker.picture()
        run.send(second.filter { $0.place != 3 })
        run.send(third.filter { $0.place != 3 })
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.send(second.filter { $0.place == 3 })
        XCTAssertEqual(run.taken(), ["2.3", "2 whole", "3.0", "3.1", "3.2"])
        run.send(third.filter { $0.place == 3 })
        XCTAssertEqual(run.taken(), ["3.3", "3 whole"])
    }

    /// A later picture is heard before an earlier one. Sources that are in
    /// it have gone past the earlier one, and nobody waits for them there.
    func testALaterPictureComesFirst() {
        var run = started()
        let second = run.maker.picture(without: [2, 3])
        let third = run.maker.picture()
        run.send(third.filter { $0.place > 1 })
        XCTAssertEqual(run.taken(), [])
        run.send(second)
        XCTAssertEqual(run.taken(), ["absent", "absent", "2.0", "2.1", "2 broken"])
        run.send(third.filter { $0.place < 2 })
        XCTAssertEqual(run.taken(), ["3.0!", "3.1!", "3.2!", "3.3!", "3 broken"])
    }

    /// The later picture was here first, so the time of the earlier one has
    /// begun already when its first packet comes.
    func testTheTimeRunsFromALaterPictureThatCameFirst() {
        var run = started()
        let second = run.maker.picture(without: [3])
        run.send(run.maker.picture().filter { $0.place == 3 })
        run.pass(20)
        run.send(second.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), ["absent", "2.0"])
        run.pass(29)
        XCTAssertEqual(run.taken(), [])
        run.pass(1)
        XCTAssertEqual(run.taken(), ["2 broken"], "the loss has been told")
    }

    /// What a source sends is behind what it sent before. An older time stamp
    /// gets no place in front of a picture that has begun to leave.
    func testAnOlderTimeStampOfASourceHasNoPlace() {
        var run = started()
        run.send(run.maker.picture().filter { $0.place != 3 })
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.maker.restart(number: 12, timeStamp: run.maker.timeStamp &- VideoMaker.step * 3 / 2)
        run.send(run.maker.picture().filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), [])
        run.pass(200)
        XCTAssertEqual(run.taken(), ["noKeyPicture", "unfinished", "2 broken"])

        // Nor in front of one that waits for its first strip.
        run = started()
        let waiting = run.maker.picture()
        run.send(waiting.filter { $0.place == 1 })
        run.maker.restart(number: 12, timeStamp: run.maker.timeStamp &- VideoMaker.step * 3 / 2)
        run.send(run.maker.picture().filter { $0.place == 1 })
        run.send(waiting.filter { $0.place != 1 })
        XCTAssertEqual(run.taken(), whole(2))
    }

    /// Three strips of a picture are lost, and the fourth comes when the next
    /// picture has begun to leave. It is too late for it then: a decoder
    /// takes strips in their order.
    func testAStripBehindTheBeginningOfTheNextPicture() {
        var run = started()
        var late = run.maker.picture().filter { $0.place == 3 }
        var next = run.maker.picture()
        run.send(next.filter { $0.place != 3 })
        run.pass(50)
        XCTAssertEqual(run.taken(), ["packets(2)", "packets(2)", "packets(2)", "3.0!", "3.1!", "3.2!"])
        run.send(late)
        XCTAssertEqual(run.taken(), [])
        run.send(next.filter { $0.place == 3 })
        XCTAssertEqual(run.taken(), ["3.3!", "3 broken"])

        // Without a hole that has told it, it is told now: the late strip is
        // not given out, and what follows it lacks it.
        run = started()
        late = run.maker.picture(without: [0, 1, 2])
        next = run.maker.picture()
        run.send(next.filter { $0.place != 3 })
        XCTAssertEqual(run.taken(), ["3.0", "3.1", "3.2"])
        run.send(late)
        XCTAssertEqual(run.taken(), [])
        run.send(next.filter { $0.place == 3 })
        XCTAssertEqual(run.taken(), ["absent", "3.3!", "3 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// The time of a picture runs from the first packet of a later one, also
    /// when that one waited behind a hole, and its strip is lost with it.
    func testTheTimeRunsFromAPacketThatWaitedBehindAHole() {
        var run = started()
        run.send(run.maker.picture().filter { !($0.place == 0 && $0.packet.header.marker) })
        let next = run.maker.picture().filter { $0.place == 2 }
        run.send(next.filter(\.packet.header.marker))
        run.pass(30)
        // Its first packet is lost. Another later one comes at last.
        run.send(run.maker.picture().filter { $0.place == 3 && !$0.packet.header.marker })
        run.pass(19)
        XCTAssertEqual(run.taken(), [])
        run.pass(1)
        XCTAssertEqual(run.taken(), ["packets(1)", "unfinished", "2.1!", "2.2!", "2.3!", "2 broken"])
    }

    /// All counters go through zero, and so do the source identifiers.
    func testEveryCounterBeginsAnew() {
        var run = Run(VideoMaker(firstSource: 0xffff_fffe, sequence: 65_500, number: 65_520,
                                 timeStamp: 0xffff_f000))
        run.picture(key: true)
        for _ in 1..<40 { run.picture() }
        run.pass(100)
        XCTAssertEqual(run.taken(), whole(0, key: true) + (1..<40).flatMap { whole($0) })
        XCTAssertLessThan(run.maker.number, 1_000)
        XCTAssertLessThan(run.maker.timeStamp, 0xffff_f000)
    }

    /// Longer than the decoding numbers go round, twice.
    func testALongRun() {
        var run = started()
        for picture in 2..<33_000 {
            run.send(run.maker.picture(sizes: [[10], [10], [10], [10]]))
            if picture % 64 == 0 { run.pass(16) }
            guard run.taken().last == "\(picture) whole" else { return XCTFail("picture \(picture)") }
        }
    }

    // MARK: Loss

    /// A packet that does not come: the wait is 50 ms from the first packet
    /// behind the hole, and everything after it says so until a key picture.
    func testALostPacket() {
        var run = started()
        var packets = run.maker.picture()
        packets.removeAll { $0.place == 1 && $0.packet.header.marker }
        run.send(packets)
        XCTAssertEqual(run.taken(), ["2.0"], "2.2 may follow 2.1, which can still come")
        run.pass(16)
        let hole = run.time
        run.send(run.maker.picture())
        XCTAssertEqual(run.assembler.deadline, hole + 50 * Self.ms)
        run.pass(49)
        XCTAssertEqual(run.taken(), [])
        run.pass(1)
        XCTAssertEqual(run.taken(), ["packets(1)", "2.2!", "2.3!", "2 broken",
                                     "3.0!", "3.1!", "3.2!", "3.3!", "3 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture()
        XCTAssertEqual(run.taken(), ["4.0!", "4.1!", "4.2!", "4.3!", "4 broken"])
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(5, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A late packet that comes in time leaves no trace.
    func testALatePacket() {
        var run = started()
        let packets = run.maker.picture()
        run.send(packets.filter { !($0.place == 1 && $0.packet.header.marker) })
        run.pass(16)
        run.send(run.maker.picture())
        run.pass(40)
        run.send(packets.filter { $0.place == 1 && $0.packet.header.marker })
        XCTAssertEqual(run.taken(), whole(2) + whole(3))
        XCTAssertNil(run.assembler.deadline)
    }

    /// A strip's times are those of all its packets, and the ones that waited
    /// behind a hole came before the one that filled it.
    func testTheTimesOfAStripWithALatePacket() {
        var run = started()
        let packets = run.maker.picture().filter { $0.place == 0 }
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(run.assembler.receive(packets[1].packet, at: 2_000 * Self.ms), [])
        for case .strip(let strip) in run.assembler.receive(packets[0].packet, at: 2_030 * Self.ms) {
            XCTAssertEqual(strip.firstArrival, 2_000 * Self.ms)
            XCTAssertEqual(strip.lastArrival, 2_030 * Self.ms)
            return
        }
        XCTFail("no strip")
    }

    /// A strip that comes in front of a lost one is not told to follow a
    /// loss: the decoder has all it needs for it.
    func testAStripInFrontOfALostOne() {
        var run = started()
        let packets = run.maker.picture()
        run.send(packets.filter { $0.place > 0 && !($0.place == 3 && $0.packet.header.marker) })
        run.send(run.maker.picture().filter { $0.place == 3 })
        run.pass(40)
        run.send(packets.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.pass(10)
        XCTAssertEqual(run.taken(), ["packets(1)", "2 broken"])
    }

    /// A key picture that waits behind a loss ends the wait for everything
    /// in front of it, and nobody has to ask for another one.
    func testAKeyPictureBehindALoss() {
        var run = started()
        var packets = run.maker.picture()
        packets.removeAll { $0.place == 2 }
        run.send(packets)
        packets = run.maker.picture()
        packets.removeAll { $0.place == 2 && $0.packet.header.marker }
        run.send(packets)
        run.send(run.maker.picture(key: true))
        XCTAssertEqual(run.taken(), ["2.0", "2.1"])
        run.pass(50)
        XCTAssertEqual(run.taken(), ["2 broken"] + whole(4, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.picture()
        XCTAssertEqual(run.taken(), whole(5))
    }

    /// The end of a strip is missing, and a key picture has made that good
    /// before the wait for it is over. The same source's strip of the key
    /// picture is still on its way: until that is lost as well, nobody has to
    /// ask.
    func testAHoleInFrontOfAStripThatAKeyPictureWaitsFor() {
        for comes in [true, false] {
            var run = started()
            run.picture(lost: [0])
            run.picture()
            run.pass(50)
            // The second of three packets of a strip at place 2.
            let broken = run.maker.picture(sizes: [[1_500], [1_500], [2_500], [1_500]])
            let piece = broken.firstIndex { $0.place == 2 }! + 1
            run.send(broken.indices.filter { $0 != piece }.map { broken[$0] })
            XCTAssertTrue(run.assembler.needsKeyPicture)
            run.pass(16)
            let key = run.maker.picture(key: true)
            run.send(key.filter { $0.place != 2 })
            XCTAssertFalse(run.assembler.needsKeyPicture)
            _ = run.taken()
            run.pass(40)
            XCTAssertFalse(run.assembler.needsKeyPicture)
            XCTAssertEqual(run.taken(), [])
            if comes {
                run.send(key.filter { $0.place == 2 })
                XCTAssertEqual(run.taken(), ["5.2", "5.3", "5 whole"])
                run.picture()
                XCTAssertEqual(run.taken(), whole(6))
            } else {
                run.pass(160)
                XCTAssertEqual(run.taken(), ["unfinished", "5.3!", "5 broken"])
                XCTAssertTrue(run.assembler.needsKeyPicture)
            }
        }
    }

    /// Whether the strip behind a hole has its beginning shows in its first
    /// unit.
    func testAStripBehindAHoleWithoutItsBeginning() {
        for missing in 0..<2 {
            var run = started()
            var packets = run.maker.picture(sizes: [[50], [50], [50, 50, 50], [50]])
            packets.remove(at: 2 + missing)
            run.send(packets)
            run.pass(50)
            XCTAssertEqual(run.taken(), ["2.0", "2.1", "packets(1)", "2.3!", "2 broken"])
            XCTAssertTrue(run.assembler.needsKeyPicture)
        }
        // And in its first piece, if it comes in pieces: one loss, told once.
        var run = started()
        var packets = run.maker.picture()
        packets.remove(at: 4)
        run.send(packets)
        run.pass(50)
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "packets(1)", "2.3!", "2 broken"])
    }

    /// A whole picture is lost from every source: nothing of it is ever
    /// seen, and still what follows knows.
    func testAWholePictureIsLost() {
        var run = started()
        run.maker.picture()
        run.picture()
        XCTAssertEqual(run.taken(), [])
        run.pass(34)
        XCTAssertEqual(run.taken(), Array(repeating: "packets(2)", count: 4)
            + ["3.0!", "3.1!", "3.2!", "3.3!", "3 broken"])
        run.maker.picture()
        run.picture(key: true)
        run.pass(34)
        XCTAssertEqual(run.taken(), whole(5, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A source that is first heard in the middle of a strip.
    func testASourceHeardInTheMiddleOfAStrip() {
        var run = Run()
        run.picture(key: true, lost: [3])
        var packets = run.maker.picture(sizes: [[50], [50], [50], [50, 50]])
        packets.remove(at: 3)
        run.send(packets)
        XCTAssertEqual(run.taken(), ["0.0k", "0.1", "0.2", "absent", "unfinished", "0 broken",
                                     "1.0!", "1.1!", "1.2!", "1 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// The key picture itself loses a piece: it does not count as one.
    func testAKeyPictureWithAHole() {
        var run = started()
        var packets = run.maker.picture(key: true)
        packets.remove(at: 1)
        run.send(packets)
        run.pass(50)
        XCTAssertEqual(run.taken(), ["packets(1)", "2.1!", "2.2!", "2.3!", "2 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(3, key: true))
    }

    /// The time of a picture is over while its source waits behind a hole.
    /// That hole has time left, and what is late there may be the key strip
    /// of the next picture.
    func testGivingUpAPictureSparesTheNextOne() {
        var run = started()
        run.send(run.maker.picture().filter { !($0.place == 0 && $0.packet.header.marker) })
        run.pass(16)
        let next = run.maker.picture(key: true)
        run.send(next.filter { $0.place != 0 })
        run.pass(24)
        run.send(next.filter { $0.place == 0 && $0.packet.header.marker })
        XCTAssertEqual(run.taken(), [])
        run.pass(26)
        XCTAssertEqual(run.taken(), ["unfinished", "2.1!", "2.2!", "2.3!", "2 broken"])
        run.pass(14)
        run.send(next.filter { $0.place == 0 && !$0.packet.header.marker })
        XCTAssertEqual(run.taken(), [])
        run.pass(10)
        XCTAssertEqual(run.taken(), whole(3, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The time of a picture is over while its key strip is here, behind a
    /// hole that is younger.
    func testAKeyStripBehindAYoungHole() {
        var run = started()
        run.send(run.maker.picture().filter { !($0.place == 0 && $0.packet.header.marker) })
        let key = run.maker.picture(key: true)
        run.send(key.filter { $0.place != 0 })
        run.send(run.maker.picture().filter { $0.place != 0 })
        run.pass(20)
        run.send(key.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), [])
        run.pass(30)
        XCTAssertEqual(run.taken(), ["2.1!", "2.2!", "2.3!", "2 broken"] + whole(3, key: true))
    }

    /// The rest of a strip comes when it has been given up. It is not a
    /// strip of its own.
    func testTheRestOfAStripThatWasGivenUp() {
        var run = started()
        let packets = run.maker.picture(sizes: [[50], [50], [50], [50, 50]])
        run.send(Array(packets.dropLast()))
        run.pass(200)
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2", "unfinished", "2 broken"])
        run.send(Array(packets.suffix(1)))
        run.pass(200)
        XCTAssertEqual(run.taken(), [])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// A key picture ends the wait for the pictures in front of it. What was
    /// open there is let go of, too.
    func testNothingIsKeptOfPicturesThatWereSkipped() {
        var run = started()
        run.send(run.maker.picture().filter { !($0.place == 1 && $0.packet.header.marker) })
        // The strip at place 0 of the next picture stays open as well.
        run.send(Array(run.maker.picture().prefix(1)))
        run.send(run.maker.picture(key: true).filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), ["2.0"])
        run.pass(50)
        run.send(run.maker.picture(key: true))
        run.pass(200)
        XCTAssertEqual(run.taken().suffix(5), ArraySlice(whole(5, key: true)))
        XCTAssertEqual(run.assembler.bytesHeld, 0)
        XCTAssertNil(run.assembler.deadline)
    }

    /// The key strip comes when its picture has been given up, and the
    /// others of it have left. It begins anew all the same, because any key
    /// strip does, and what its picture lacks is a loss like any other.
    func testAKeyStripThatComesAfterItsPicture() {
        var run = started()
        let packets = run.maker.picture(key: true)
        run.send(packets.filter { $0.place != 0 })
        run.pass(200)
        XCTAssertEqual(run.taken(), ["unfinished", "2.1!", "2.2!", "2.3!", "2 broken"])
        run.send(packets.filter { $0.place == 0 })
        XCTAssertEqual(run.taken(), ["2.0k"])
        run.send(run.maker.picture())
        XCTAssertEqual(run.taken(), ["absent", "absent", "absent", "2 broken",
                                     "3.0!", "3.1!", "3.2!", "3.3!", "3 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(4, key: true) + whole(5))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A network that stands still for a moment loses nothing.
    func testAStalledLineIsNotALoss() {
        var run = started()
        let packets = run.maker.picture()
        run.send(Array(packets.prefix(5)))
        run.pass(199)
        run.send(Array(packets.dropFirst(5)))
        XCTAssertEqual(run.taken(), whole(2))
    }

    func testARefusedPacketIsALoss() {
        var run = started()
        var packets = run.maker.picture()
        let bad = packets[2].packet.header
        // Its piece cut off, the decoding number still there.
        let head = Array(packets[2].packet.bytes[packets[2].packet.content].prefix(5))
        packets[2].packet = VideoMaker.packet(head, marker: false, sequence: bad.sequence, timeStamp: bad.timeStamp,
                                              source: bad.source)
        run.send(packets)
        XCTAssertEqual(run.taken(), ["2.0", "refused(PlusARD.VideoUnitRefusal.empty)", "2.2!", "2.3!", "2 broken"])
    }

    /// Too short to have a decoding number.
    func testAPacketWithoutANumber() {
        var run = started()
        var packets = run.maker.picture()
        let bad = packets[2].packet.header
        packets[2].packet = VideoMaker.packet([2, 1, 0], marker: false, sequence: bad.sequence,
                                              timeStamp: bad.timeStamp, source: bad.source)
        run.send(packets)
        XCTAssertEqual(run.taken(), ["2.0", "refused(PlusARD.VideoUnitRefusal.short)", "2.2!", "2.3!", "2 broken"])
    }

    /// The piece behind a hole has a wrong decoding number. The next key
    /// picture makes that good like any other loss.
    func testAWrongDecodingNumberBehindAHole() {
        for wrong in [UInt16(30_000), 2_000] {
            var run = started()
            var packets = run.maker.picture()
            let header = packets[7].packet.header
            var content = Array(packets[7].packet.bytes[packets[7].packet.content])
            let number = UInt16(content[3]) << 8 | UInt16(content[4])
            content.replaceSubrange(3..<5, with: [UInt8((number &+ wrong) >> 8), UInt8((number &+ wrong) & 0xff)])
            packets[7].packet = VideoMaker.packet(content, marker: true, sequence: header.sequence,
                                                  timeStamp: header.timeStamp, source: header.source)
            packets.remove(at: 6)
            run.send(packets)
            run.pass(50)
            XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2", "packets(1)", "2 broken"])
            for picture in [3, 6] {
                run.picture(key: true)
                run.picture()
                run.picture()
                XCTAssertEqual(run.taken(), whole(picture, key: true) + whole(picture + 1) + whole(picture + 2))
            }
            XCTAssertFalse(run.assembler.needsKeyPicture)
        }
    }

    /// The end of a picture behind a loss says which places have lost their newest
    /// strip: until one comes there again, and not where the Mac left one out.
    func testTheEndsSayWhereSomethingIsLost() {
        var run = started()
        XCTAssertEqual(run.lost, ["0", "1"])
        run.lost = []
        run.picture(lost: [1])
        run.pass(34)
        run.picture(lost: [3])
        run.pass(34)
        run.picture()
        run.picture(without: [2])
        run.pass(50)
        run.picture()
        run.pass(50)
        XCTAssertEqual(run.lost, ["2: 1", "3: 3", "4: ", "5: ", "6: "])
        // A strip that was left out behind a lost one of its place brings nothing.
        run.lost = []
        run.picture(lost: [2])
        run.pass(34)
        run.picture(without: [2])
        run.picture()
        run.pass(50)
        XCTAssertEqual(run.lost, ["7: 2", "8: 2", "9: "])
        // The key picture ends it, whatever is unfinished.
        run.lost = []
        run.send(run.maker.picture().filter { $0.place < 2 })
        run.picture(key: true)
        run.picture()
        run.pass(50)
        XCTAssertEqual(run.lost, ["10: 23", "11", "12"])
    }

    /// Behind a loss the key picture ends the picture in front of it before its last
    /// source can go on. The decoding numbers say all the same what became of a strip
    /// of which nothing is here.
    func testTheKeyPictureComesRightBehindAStripThatIsLeftOut() {
        // Picture 2 has lost a strip, and that is known.
        func behindALoss() -> Run {
            var run = started()
            run.picture(lost: [1])
            run.picture()
            run.pass(50)
            XCTAssertEqual(run.lost, ["0", "1", "2: 1", "3: "])
            run.lost = []
            return run
        }
        for isNewGroup in [false, true] {
            for (without, lost, said) in [([3], [], ""), ([], [3], "3"), ([2, 3], [], ""), ([3], [2], "23"), ([], [2, 3], "23"),
                                          ([2], [], "23")] as [(Set<Int>, Set<Int>, String)] {
                var run = behindALoss()
                run.send(run.maker.picture(without: without).filter { !lost.contains($0.place) })
                if isNewGroup { run.maker.restart(firstSource: 0x9000, number: run.maker.number) }
                run.send(run.maker.picture(key: true))
                // In the last case the strip at place 3 is here, and is not given out.
                XCTAssertEqual(run.lost.first, "4: \(said)", "without \(without), lost \(lost), a new group: \(isNewGroup)")
            }
        }
        // A second picture lacks the same strip, and none of it leaves any more.
        var run = behindALoss()
        run.send(run.maker.picture(without: [3]))
        run.send(run.maker.picture(without: [3]))
        run.send(run.maker.picture(key: true))
        XCTAssertEqual(run.lost.first, "4: ")
        // Numbers that begin anew say nothing.
        run = behindALoss()
        run.send(run.maker.picture(without: [3]))
        run.maker.restart(number: 7)
        run.send(run.maker.picture(key: true))
        XCTAssertEqual(run.lost.first, "4: 3")
    }

    // MARK: What is no unit (23.2, item 4)

    /// Packets of types that are no units are dropped without a word,
    /// whatever is in them and however short they are.
    func testPacketsThatAreNoUnits() {
        for content in [[], [7], [0, 1], [0x80, 0, 0xff, 0xff, 1, 2, 3], [0, 0, 0]] as [[UInt8]] {
            var run = started()
            for picture in 2..<22 {
                run.send(run.maker.picture())
                if picture % 5 == 0 {
                    run.send([run.maker.other(type: UInt8(50 + picture % 14), content, place: picture % 4)])
                }
                run.pass(16)
            }
            XCTAssertEqual(run.taken(), (2..<22).flatMap { whole($0) }, "\(content)")
            // One with a time stamp of its own begins no picture.
            run.maker.restart(number: 99, timeStamp: run.maker.timeStamp &+ VideoMaker.step)
            run.send([run.maker.other(type: 50, content, place: 0)])
            XCTAssertNil(run.assembler.deadline)
            run.pass(300)
            XCTAssertEqual(run.taken(), [])
            XCTAssertFalse(run.assembler.needsKeyPicture)
        }
    }

    /// Nor do they hide a loss in front of them, or end what stands around
    /// them.
    func testAPacketThatIsNoUnitBehindAHole() {
        var run = started()
        let packets = run.maker.picture()
        run.send(Array(packets.dropLast()))
        run.send([run.maker.other(type: 50, [0, 0, 1], place: 3)])
        run.pass(50)
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2", "packets(1)", "2 broken"])
        run.picture()
        XCTAssertEqual(run.taken(), ["3.0!", "3.1!", "3.2!", "3.3!", "3 broken"])

        // The hole is a loss also before the next strip shows it.
        run = started()
        let lost = run.maker.picture().filter { $0.place == 3 }.count
        run.send([run.maker.other(type: 50, [0, 0, 1], place: 3)])
        run.pass(50)
        XCTAssertEqual(run.taken(), ["packets(\(lost))"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        run.pass(50)
        XCTAssertEqual(run.taken(), whole(3, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    // MARK: Strips that are absent (24.2)

    /// A strip is absent, and its source goes on with the next sequence
    /// number: the Mac left it out, and nothing behind it needs it. The end of
    /// the picture says so, and nobody asks for anything.
    func testAStripThatTheMacLeavesOut() {
        for place in 0..<4 {
            var run = started()
            run.send(run.maker.picture(without: [place]))
            XCTAssertEqual(run.taken(), (0..<place).map { "2.\($0)" })
            run.send(run.maker.picture())
            XCTAssertEqual(run.taken(), (place + 1..<4).map { "2.\($0)" } + ["2 cut \(place)"] + whole(3))
            XCTAssertFalse(run.assembler.needsKeyPicture)
            XCTAssertNil(run.assembler.deadline)
        }
    }

    /// So a Mac cuts pictures when much changes at once: in the middle of one,
    /// then whole ones, and it goes on at the beginning of one or in another.
    func testSeveralStripsThatTheMacLeavesOut() {
        var run = started()
        run.send(run.maker.picture(without: [2, 3]))
        run.maker.skip(5)
        run.pass(100)
        XCTAssertEqual(run.taken(), ["2.0", "2.1"], "nothing says yet what became of the rest")
        run.send(run.maker.picture(without: [0]))
        run.send(run.maker.picture())
        XCTAssertEqual(run.taken(), ["2 cut 23", "8.1", "8.2", "8.3", "8 cut 0"] + whole(9))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The Mac leaves out the two lower strips for a while, as it does at the
    /// beginning of a session. The first of these pictures waits 50 ms for
    /// them, and the others 10 (row 113).
    func testTheSameStripsAreLeftOutForAWhile() {
        var run = started()
        for _ in 2...4 { run.picture(without: [2, 3]) }
        XCTAssertEqual(run.taken(), ["2.0", "2.1"])
        XCTAssertEqual(run.assembler.deadline, run.time + 18 * Self.ms)
        run.picture(without: [2, 3])
        run.pass(2)
        // 4 was overtaken 18 ms ago, and 5 is the newest.
        XCTAssertEqual(run.taken(), ["2 cut 23", "3.0", "3.1", "3 cut 23", "4.0", "4.1", "4 cut 23", "5.0", "5.1"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.send(run.maker.picture(without: [2, 3]))
        run.pass(9)
        XCTAssertEqual(run.taken(), [])
        run.pass(1)
        XCTAssertEqual(run.taken(), ["5 cut 23", "6.0", "6.1"])
        // They speak again, and are waited for as before.
        run.send(run.maker.picture())
        XCTAssertEqual(run.taken(), ["6 cut 23"] + whole(7))
        run.picture(without: [3])
        run.send(run.maker.picture(without: [3]))
        run.pass(49)
        XCTAssertEqual(run.taken(), ["8.0", "8.1", "8.2"])
        run.pass(1)
        XCTAssertEqual(run.taken(), ["8 cut 3", "9.0", "9.1", "9.2"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// Nothing says at first that a strip was lost and not left out. Its source
    /// does when it goes on, and then it is a loss like any other.
    func testALossThatLooksLikeAStripThatWasLeftOut() {
        var run = started()
        run.picture(lost: [3])
        for _ in 3...5 { run.picture(without: [3]) }
        run.pass(2)
        XCTAssertEqual(run.taken().filter { !$0.contains(".") }, ["2 cut 3", "3 cut 3", "4 cut 3"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.send(run.maker.picture())
        run.pass(50)
        XCTAssertEqual(run.taken(), ["packets(2)", "absent", "5 broken", "6.0!", "6.1!", "6.2!", "6.3!", "6 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// Packets behind a hole say that the strip was lost before its time is
    /// over.
    func testAHoleIsKnownBeforeTheTimeIsOver() {
        var run = started()
        run.picture(lost: [3])
        run.send(run.maker.picture())
        run.pass(49)
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.pass(1)
        XCTAssertEqual(run.taken().filter { $0.contains("cut") }, [])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// The Mac leaves out a strip of the key picture itself: also that one
    /// it cannot have built on.
    func testAStripThatTheMacLeavesOutOfAKeyPicture() {
        var run = started()
        run.picture(key: true, without: [1])
        run.picture()
        XCTAssertEqual(run.taken(), ["2.0k", "2.2", "2.3", "2 cut 1"] + whole(3))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// One strip is left out, and a packet of the next one of its source is
    /// lost: nothing tells the two apart, and it is a loss.
    func testAStripThatIsLeftOutInFrontOfALoss() {
        var run = started()
        run.picture(without: [2])
        let next = run.maker.picture()
        run.send(next.filter { !($0.place == 2 && !$0.packet.header.marker) })
        run.pass(50)
        run.picture()
        XCTAssertFalse(run.taken().contains { $0.contains("cut") || $0.hasSuffix("whole") })
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// A strip is left out behind a loss: it is no second one, and it does not
    /// make the first one good.
    func testAStripThatIsLeftOutBehindALoss() {
        var run = started()
        run.picture(lost: [1])
        run.pass(34)
        run.picture(without: [2])
        run.pass(50)
        run.picture()
        XCTAssertFalse(run.taken().contains { $0.contains("cut") || $0.hasSuffix("whole") })
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(5, key: true) + whole(6))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A packet inside a strip is lost, and the rest of it comes. Then the Mac
    /// leaves that strip out for a while, also of the key picture. The hole was
    /// in front of the broken strip, and says nothing about those behind it.
    func testAStripThatIsLeftOutBehindABrokenOne() {
        var maker = VideoMaker()
        maker.pieceBytes = 500
        var run = started(maker)
        var broken = run.maker.picture()
        broken.remove(at: broken.count - 2)
        run.send(broken)
        run.pass(50)
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(without: [3])
        _ = run.taken()
        run.picture(key: true, without: [3])
        run.picture(without: [3])
        run.pass(50)
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.picture()
        XCTAssertEqual(run.taken().filter { !$0.hasPrefix("3") },
                       ["4.0k", "4.1", "4.2", "4 cut 3", "5.0", "5.1", "5.2", "5 cut 3"] + whole(6))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// Two strips of a key picture come so much sooner than the key strip that
    /// they are given up, and the decoder never has them. The Mac did send
    /// them, so it did not leave them out, and what builds on them is no good.
    func testStripsThatCameTooSoonWereNotLeftOut() {
        var run = started()
        let key = run.maker.picture(key: true)
        run.send(key.filter { $0.place > 1 })
        run.pass(200)
        run.send(key.filter { $0.place < 2 })
        for _ in 3...6 { run.picture(without: [2, 3]) }
        XCTAssertFalse(run.taken().contains { $0.hasPrefix("2 cut") })
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture()
        XCTAssertFalse(run.taken().contains { $0.hasSuffix("whole") })
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(8, key: true))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A strip that comes behind the time of its picture needs a key picture.
    /// That one is enough also when it lacks the strip of the same source.
    func testAKeyPictureEndsWhatCameTooLate() {
        var run = started()
        let late = run.maker.picture()
        run.send(late.filter { $0.place != 3 })
        run.pass(16)
        for _ in 3...6 { run.picture(without: [3]) }
        run.send(late.filter { $0.place == 3 })
        for _ in 7...20 { run.picture(without: [3]) }
        XCTAssertTrue(run.assembler.needsKeyPicture)
        _ = run.taken()
        run.picture(key: true, without: [3])
        run.picture(without: [3])
        run.pass(10)
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.picture()
        XCTAssertEqual(Array(run.taken().suffix(7)), ["22.2", "22 cut 3"] + whole(23))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The Mac leaves out the end of the last picture before a still screen.
    /// Nothing comes that could show the rest, so a key picture has to.
    func testAStripThatIsLeftOutBeforeAStillScreen() {
        var run = started()
        run.send(run.maker.picture(without: [3]))
        run.pass(199)
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.pass(1)
        XCTAssertEqual(run.taken(), ["unfinished", "2 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// Row 113: picture after picture lacks the same strip, and its rows stay
    /// old. A key picture is asked for then, but nothing is lost: what comes
    /// meanwhile is given out.
    func testTheSameStripIsLeftOutAgainAndAgain() {
        var limits = ARDLimits.standard
        limits.picturesCut = 3
        var run = started(limits: limits)
        for _ in 2...4 { run.picture(without: [2]) }
        run.picture()
        XCTAssertEqual(run.taken().filter { !$0.contains(".") }, ["2 cut 2", "3 cut 2", "4 cut 2", "5 whole"])
        for _ in 6...9 { run.picture(without: [2]) }
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.picture(without: [2, 3])
        XCTAssertEqual(run.taken(), ["6.0", "6.1", "6.3", "6 cut 2", "7.0", "7.1", "7.3", "7 cut 2", "8.0", "8.1", "8.3",
                                     "8 cut 2", "9.0", "9.1", "9.3", "absent", "9 cut 2", "10.0", "10.1"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(without: [2])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        // The rows come, by themselves or with the key picture.
        run.picture()
        run.picture()
        XCTAssertEqual(run.taken().filter { !$0.contains(".") }, ["10 cut 23", "11 cut 2", "12 whole", "13 whole"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// When the key picture lacks that strip as well, another one is asked for
    /// only after as many pictures more.
    func testAKeyPictureWithoutTheOldRows() {
        var limits = ARDLimits.standard
        limits.picturesCut = 3
        var run = started(limits: limits)
        for _ in 2...6 { run.picture(without: [3]) }
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true, without: [3])
        XCTAssertFalse(run.assembler.needsKeyPicture, "it is here")
        run.picture(without: [3])
        XCTAssertEqual(run.taken().filter { !$0.contains(".") },
                       ["2 cut 3", "3 cut 3", "4 cut 3", "absent", "5 cut 3", "6 cut 3", "7 cut 3"])
        run.picture(without: [3])
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.picture(without: [3])
        run.picture()
        XCTAssertEqual(run.taken().filter { !$0.contains(".") }, ["8 cut 3", "absent", "9 cut 3", "10 cut 3", "11 whole"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// No row is older than two pictures when another strip is left out each
    /// time, however long that goes on.
    func testAnotherStripIsLeftOutEachTime() {
        var limits = ARDLimits.standard
        limits.picturesCut = 3
        var run = started(limits: limits)
        for picture in 2...40 { run.picture(without: [picture % 4]) }
        run.picture()
        let ends = run.taken().filter { !$0.contains(".") }
        XCTAssertEqual(ends, (2...40).map { "\($0) cut \($0 % 4)" } + ["41 whole"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The source falls silent while the others go on: 50 ms from the first
    /// packet of a later picture. Whether it is the Mac or the network, its next
    /// packet will say.
    func testASourceThatDisappears() {
        var run = started()
        run.picture(lost: [3])
        let overtaken = run.time
        run.send(run.maker.picture().filter { $0.place != 3 })
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        XCTAssertEqual(run.assembler.deadline, overtaken + 50 * Self.ms)
        run.pass(50)
        XCTAssertEqual(run.taken(), ["2 cut 3", "3.0", "3.1", "3.2"])
        // A key picture without it is not whole either.
        run.picture(key: true, lost: [3])
        XCTAssertEqual(run.taken(), ["3 cut 3", "4.0k", "4.1", "4.2"])
        run.picture(lost: [3])
        run.pass(34)
        XCTAssertEqual(run.taken(), ["4 cut 3", "5.0", "5.1", "5.2"])
        XCTAssertFalse(run.assembler.needsKeyPicture)
        // It comes back with a key picture, behind a hole of its own.
        run.picture(key: true)
        run.pass(34)
        run.picture()
        XCTAssertEqual(run.taken(), ["5 broken"] + whole(6, key: true) + whole(7))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// The last strip before a still screen is lost, or the end of it:
    /// nothing goes past it, and only the silence shows the hole.
    func testTheLastStripBeforeAStillScreenIsLost() {
        for missing in [1, 2] {
            var run = started()
            run.send(run.maker.picture().dropLast(missing))
            XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
            XCTAssertEqual(run.assembler.deadline, run.time + 200 * Self.ms)
            run.pass(199)
            XCTAssertEqual(run.taken(), [])
            run.pass(1)
            XCTAssertEqual(run.taken(), ["unfinished", "2 broken"])
            XCTAssertTrue(run.assembler.needsKeyPicture)
            XCTAssertNil(run.assembler.deadline)
            XCTAssertEqual(run.assembler.bytesHeld, 0)
            // The hole shows with the next packet, and what it held is over.
            run.send(run.maker.picture(key: true))
            run.pass(50)
            XCTAssertEqual(run.taken(), whole(3, key: true))
            XCTAssertFalse(run.assembler.needsKeyPicture)
        }
    }

    /// The same for the very first picture.
    func testTheLastStripOfTheFirstPictureBeforeAStillScreenIsLost() {
        var run = Run()
        run.send(run.maker.picture(key: true).filter { $0.place != 3 })
        run.pass(200)
        XCTAssertEqual(run.taken(), ["0.0k", "0.1", "0.2", "unfinished", "0 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// An ordinary still screen is no loss, however long it is, and nothing
    /// waits in it.
    func testAStillScreenIsNoLoss() {
        var run = started()
        run.picture()
        XCTAssertNil(run.assembler.deadline)
        run.pass(6_000)
        run.picture()
        XCTAssertEqual(run.taken(), whole(2) + whole(3))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// Strips that come when their pictures have been given up are over.
    /// They bring one loss, which nothing showed before, and their source is
    /// taken again with its next one.
    func testStripsThatComeTooLate() {
        var run = started()
        let second = run.maker.picture(), third = run.maker.picture()
        run.send(second.filter { $0.place != 1 })
        run.pass(16)
        run.send(third.filter { $0.place != 1 })
        run.pass(50)
        XCTAssertEqual(run.taken(), ["2.0", "2.2", "2.3", "2 cut 1", "3.0"])
        run.send(second.filter { $0.place == 1 })
        XCTAssertEqual(run.taken(), [])
        XCTAssertGreaterThan(run.assembler.bytesHeld, 0, "it may be of a new beginning")
        run.send(third.filter { $0.place == 1 })
        XCTAssertEqual(run.taken(), ["absent", "3.1!", "3.2!", "3.3!", "3 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.bytesHeld, 0)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(4, key: true))
        XCTAssertNil(run.assembler.deadline)
    }

    // MARK: The end of a strip

    /// No marker is ever set: a new time stamp ends the strip, one picture
    /// later.
    func testMarkersThatNeverCome() {
        var maker = VideoMaker()
        maker.marksEnds = false
        var run = Run(maker)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), [])
        run.picture()
        run.picture()
        XCTAssertEqual(run.taken(), whole(0, key: true) + whole(1))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    // MARK: A new beginning

    /// Right behind the first key picture the same sources begin their
    /// decoding numbers anew, with a second one. (It froze for good, and
    /// nobody was asked.)
    func testASecondKeyPictureRightBehindTheFirst() {
        for number in [UInt16(3), 40_000, 65_000] {
            for lost in [nil, 0, 1, 2] as [Int?] {
                var run = Run(VideoMaker(number: 20_000))
                run.picture(key: true)
                run.maker.restart(number: number)
                var packets = run.maker.picture(key: true)
                if let lost { packets.remove(at: lost) }
                run.send(packets)
                run.pass(16)
                var asked: Int?
                for picture in 2..<60 {
                    if asked == nil, run.assembler.needsKeyPicture { asked = picture }
                    run.picture(key: asked == picture - 10)
                }
                XCTAssertEqual(asked != nil, lost != nil)
                XCTAssertEqual(run.taken().suffix(50), ArraySlice((50..<60).flatMap { whole($0) }), "\(number)")
                XCTAssertFalse(run.assembler.needsKeyPicture)
            }
        }
    }

    /// The same sources begin their decoding numbers, or their time stamps
    /// too, somewhere else.
    func testCountersThatBeginAnewWithAKeyPicture() {
        for (number, timeStamp) in [(3, nil), (40_000, nil), (3, 5), (3, 0x7000_0000), (3, 0x9000_0000)]
            as [(UInt16, UInt32?)] {
            var run = started()
            run.maker.restart(number: number, timeStamp: timeStamp)
            run.picture(key: true)
            run.picture()
            run.pass(200)
            XCTAssertEqual(run.taken(), whole(2, key: true) + whole(3), "\(number)")
            XCTAssertFalse(run.assembler.needsKeyPicture)
        }
    }

    /// Their time stamps go back, and no key picture comes with it: nothing
    /// of it has a place, and that must be said.
    func testTimeStampsThatGoBackWithoutAKeyPicture() {
        var run = started()
        run.maker.restart(number: 3, timeStamp: 5)
        run.picture()
        run.picture()
        XCTAssertEqual(run.taken(), ["noKeyPicture"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, 0x5000)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(4, key: true) + whole(5))
        XCTAssertFalse(run.assembler.needsKeyPicture)
        // The same with one picture and a still screen behind it.
        run.maker.restart(number: 3, timeStamp: 5)
        run.picture()
        XCTAssertFalse(run.assembler.needsKeyPicture)
        run.pass(184)
        XCTAssertEqual(run.taken(), ["noKeyPicture"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.bytesHeld, 0)
    }

    /// One source is far ahead of the others with one strip.
    func testATimeStampFarAhead() {
        for ahead in [UInt32(4_000), 0x7fff_0000, 0x8001_0000] {
            var run = started()
            var packets = run.maker.picture()
            for at in packets.indices where packets[at].place == 1 {
                let packet = packets[at].packet
                packets[at].packet = VideoMaker.packet(
                    Array(packet.bytes[packet.content]), marker: packet.header.marker, sequence: packet.header.sequence,
                    timeStamp: packet.header.timeStamp &+ ahead, source: packet.header.source)
            }
            run.send(packets)
            for _ in 0..<20 { run.picture() }
            XCTAssertTrue(run.assembler.needsKeyPicture, "\(ahead)")
            for _ in 0..<2 { run.picture(key: true) }
            run.words = []
            run.picture()
            XCTAssertEqual(run.taken(), whole(25), "\(ahead)")
            XCTAssertFalse(run.assembler.needsKeyPicture)
            XCTAssertNil(run.assembler.deadline)
        }
    }

    func testANewGroupOfSources() {
        var run = started()
        run.maker.restart(firstSource: 0x9000, number: 3)
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(2, key: true) + whole(3))
        XCTAssertEqual(run.assembler.firstSource, 0x9000)
    }

    /// A packet of the old group comes late, behind the key picture of the
    /// new one. Its source must not be asked for the next key picture: it
    /// sends nothing any more, so nothing would ever come.
    func testTheSourceToAskIsOneThatStillSends() {
        var run = started()
        let late = run.maker.picture()
        run.maker.restart(firstSource: 0x9000, number: 3)
        run.picture(key: true)
        run.send(late.filter { !$0.packet.header.marker })
        // The clock goes back, so nothing has a place, and no picture ends.
        run.maker.restart(number: 3, timeStamp: run.maker.timeStamp &- 90_000)
        for _ in 0..<30 { run.picture() }
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, 0x9000)
    }

    /// The same before there is a group at all.
    func testTheSourceToAskBeforeTheStart() {
        var run = Run()
        for _ in 0..<3 { run.picture() }
        XCTAssertEqual(run.assembler.firstSource, run.maker.sources[0])
        run.maker.restart(firstSource: 0x9000, number: 3)
        for _ in 0..<30 { run.picture() }
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, 0x9000)
    }

    /// The new sources overlap the old ones. The first of the new ones is
    /// asked, though its name is one of the old group.
    func testTheSourceToAskWhenGroupsOverlap() {
        for shift in 1..<4 as Range<UInt32> {
            var run = started(VideoMaker(firstSource: 0x5000))
            run.maker.restart(firstSource: 0x5000 + shift, number: 3)
            for _ in 0..<30 { run.picture() }
            XCTAssertTrue(run.assembler.needsKeyPicture)
            XCTAssertEqual(run.assembler.firstSource, 0x5000 + shift)
        }
    }

    /// The time stamps go back without a key picture, and forward again.
    /// Whole strips had no place in between, and what comes after them
    /// depends on them.
    func testStripsWithoutAPlaceAreMissingInWhatFollows() {
        var run = started()
        let time = run.maker.timeStamp
        run.maker.restart(number: 3, timeStamp: time &- 90_000)
        run.picture()
        XCTAssertEqual(run.taken(), [])
        run.maker.restart(number: 3, timeStamp: time)
        run.picture()
        XCTAssertEqual(run.taken(), ["absent", "3.0!", "3.1!", "3.2!", "3.3!", "3 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(4, key: true))

        // The same with strips that were broken as well.
        run = started()
        run.maker.restart(number: 3, timeStamp: time &- 90_000 &+ VideoMaker.step)
        for place in 0..<4 { run.send([run.maker.other(type: 1, [], place: place, marker: true)]) }
        run.maker.restart(number: 3, timeStamp: time)
        _ = run.taken()
        run.picture()
        XCTAssertEqual(run.taken(), ["2.0!", "2.1!", "2.2!", "2.3!", "2 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
    }

    /// The old group ends with a picture that is not whole. That is over with
    /// the key picture of the new one, and nobody waits for the old sources,
    /// even when the screen is still from then on.
    func testANewGroupWhileAPictureWaits() {
        var run = started()
        run.send(run.maker.picture().filter { !($0.place == 3 && $0.packet.header.marker) })
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.maker.restart(firstSource: 0x9000, number: 3)
        run.send(run.maker.picture(key: true))
        XCTAssertEqual(run.taken(), ["2 broken"] + whole(3, key: true))
        XCTAssertNil(run.assembler.deadline)
        run.pass(300)
        XCTAssertEqual(run.taken(), [])
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A strip that is broken before the key strip gives it its place is a
    /// hole at once.
    func testABrokenStripBeforeTheStart() {
        var run = Run()
        let packets = run.maker.picture(key: true, without: [1])
        run.send([run.maker.other(type: 1, [], place: 1)])
        XCTAssertEqual(run.taken().count, 1)
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.send(packets)
        XCTAssertEqual(run.taken(), ["0.0k", "0.2!", "0.3!", "0 broken"])
    }

    func testANewGroupWithoutAKeyPicture() {
        var run = started()
        run.maker.restart(firstSource: 0x9000, number: 3)
        run.picture()
        XCTAssertEqual(run.assembler.firstSource, 0x5000)
        run.picture()
        run.picture()
        XCTAssertEqual(run.taken(), ["noKeyPicture"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, 0x9000, "the old group would not answer")
        run.picture(key: true)
        run.picture()
        XCTAssertEqual(run.taken(), whole(5, key: true) + whole(6))
    }

    /// The identifiers of the new group are close to the old ones, or some
    /// of them are the same.
    func testANewGroupCloseToTheOldOne() {
        for first in [0x4ffc, 0x4ffd, 0x4fff, 0x5001, 0x5002, 0x5003, 0x5004] as [UInt32] {
            var run = started()
            run.maker.restart(firstSource: first, number: 3)
            run.picture(key: true)
            run.picture()
            run.pass(200)
            XCTAssertEqual(run.taken(), whole(2, key: true) + whole(3), "\(first)")
            XCTAssertEqual(run.assembler.firstSource, first)
            XCTAssertFalse(run.assembler.needsKeyPicture)
            // And when its first packets are lost, with the next key picture.
            run = started()
            run.maker.restart(firstSource: first, number: 3)
            run.send(Array(run.maker.picture(key: true).dropFirst(2)))
            run.pass(60)
            XCTAssertTrue(run.assembler.needsKeyPicture, "\(first)")
            run.words = []
            run.picture(key: true)
            run.picture()
            XCTAssertEqual(run.taken().suffix(10), ArraySlice(whole(3, key: true) + whole(4)), "\(first)")
            XCTAssertFalse(run.assembler.needsKeyPicture)
        }
    }

    /// Strips of another source with a unit of a key type: they stay where
    /// they are as long as the first source has its own for that picture.
    func testAKeyUnitInAnotherStrip() {
        var run = started()
        var packets = run.maker.picture(key: true, sizes: [[50], [50], [50], [50]])
        for at in packets.indices where packets[at].place == 2 && packets[at].packet.header.marker {
            let header = packets[at].packet.header
            var content = Array(packets[at].packet.bytes[packets[at].packet.content])
            content[0] = 20 << 1
            packets[at].packet = VideoMaker.packet(content, marker: true, sequence: header.sequence,
                                                   timeStamp: header.timeStamp, source: header.source)
        }
        run.send(packets)
        run.picture()
        XCTAssertEqual(run.taken(), whole(2, key: true) + whole(3))
        XCTAssertEqual(run.assembler.firstSource, 0x5000)
    }

    /// A packet of an old group comes behind the new one's beginning. What
    /// it asks for is over with the next pictures.
    func testALatePacketOfAnOldGroup() {
        var run = started()
        let old = run.maker.picture()
        run.send(Array(old.dropLast()))
        run.maker.restart(firstSource: 0x9000, number: 3)
        run.picture(key: true)
        run.words = []
        run.send(Array(old.suffix(1)))
        for _ in 0..<5 { run.picture() }
        XCTAssertEqual(run.taken().suffix(25), ArraySlice((4..<9).flatMap { whole($0) }))
        XCTAssertFalse(run.assembler.needsKeyPicture)
        XCTAssertEqual(run.assembler.firstSource, 0x9000)
        XCTAssertNil(run.assembler.deadline)
    }

    /// Two groups have come and gone without a key picture. The third still
    /// gets a place in the table of sources, and the video goes on.
    func testAThirdGroupOfSources() {
        var run = started()
        for first in [UInt32(0x9000), 0xa000] {
            run.maker.restart(firstSource: first, number: 3)
            run.picture()
            run.picture()
        }
        run.maker.restart(firstSource: 0xb000, number: 3)
        // The key strip comes last, so the other three wait for it.
        let packets = run.maker.picture(key: true)
        run.send(packets.filter { $0.place != 0 } + packets.filter { $0.place == 0 })
        run.picture()
        XCTAssertEqual(run.taken().suffix(10), ArraySlice(whole(6, key: true) + whole(7)))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// A source makes room for a new one while its strip still waits for its
    /// turn. The strip leaves all the same.
    func testASourceThatMakesRoomWhileItsStripWaits() {
        var run = started()
        let packets = run.maker.picture()
        run.send(packets.filter { $0.place == 3 })
        run.time += Self.ms
        run.send(packets.filter { $0.place != 3 && !$0.packet.header.marker })
        var other = VideoMaker(firstSource: 0x9000, sources: 5)
        run.send(other.picture())
        XCTAssertEqual(run.taken(), [])
        run.pass(200)
        XCTAssertEqual(run.taken(), ["noKeyPicture", "unfinished", "unfinished", "unfinished", "2.3!", "2 broken"])
        XCTAssertNil(run.assembler.deadline)
        XCTAssertEqual(run.assembler.bytesHeld, 0)
    }

    // MARK: Limits (32.4, rows 58 and 64 to 66)

    /// Packets keep coming that end nothing and store nothing: sets beyond
    /// row 66. The strip is given up all the same, inside the group and
    /// outside of it.
    func testAStripThatNeverEnds() {
        var run = started()
        run.send(run.maker.picture(without: [3]))
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        for _ in 0..<19 {
            run.pass(100)
            run.send([run.maker.other(type: 32, [0, 9, 1], place: 3)])
        }
        XCTAssertEqual(run.taken(), [])
        run.pass(100)
        XCTAssertEqual(run.taken(), ["unfinished", "2 broken"])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(3, key: true))

        var stray = Run()
        _ = stray.maker.picture(key: true)
        for _ in 0..<20 {
            stray.send([stray.maker.other(type: 32, [0, 9, 1], place: 1)])
            XCTAssertFalse(stray.assembler.needsKeyPicture)
            stray.pass(100)
        }
        XCTAssertEqual(stray.taken(), ["noKeyPicture"])
        XCTAssertTrue(stray.assembler.needsKeyPicture)
    }

    func testTooManyUnitsInAStrip() {
        var run = started()
        run.send(run.maker.picture(sizes: [Array(repeating: 10, count: 64), [10], [10], [10]]))
        XCTAssertEqual(run.taken(), whole(2))
        run.send(run.maker.picture(sizes: [Array(repeating: 10, count: 65), [10], [10], [10]]))
        XCTAssertEqual(run.taken(), ["tooLarge", "3.1!", "3.2!", "3.3!", "3 broken"])
    }

    func testAStripOfTooManyBytes() {
        var limits = ARDLimits.standard
        limits.stripBytes = 3_000
        var run = started(limits: limits)
        run.send(run.maker.picture(sizes: [[1_500, 1_500], [10], [10], [10]]))
        XCTAssertEqual(run.taken(), whole(2))
        // Also when it is one unit that grows.
        run.send(run.maker.picture(sizes: [[10], [2_000, 1_001], [10], [10]]))
        XCTAssertEqual(run.taken(), ["3.0", "tooLarge", "3.2!", "3.3!", "3 broken"])
    }

    func testTooManyUnfinishedPictures() {
        var run = started()
        // The last strip of each never comes, and no time goes by.
        for _ in 0..<8 { run.send(run.maker.picture().filter { $0.place != 3 }) }
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.send(run.maker.picture().filter { $0.place != 3 })
        XCTAssertEqual(run.taken().prefix(3), ["2 cut 3", "3.0", "3.1"])
    }

    func testTooManyBytesInAll() {
        var limits = ARDLimits.standard
        limits.unfinishedBytes = 20_000
        var run = started(limits: limits)
        for _ in 0..<6 {
            run.send(run.maker.picture().filter { $0.place != 3 })
            XCTAssertLessThanOrEqual(run.assembler.bytesHeld, 20_000)
        }
        XCTAssertTrue(run.taken().contains("tooLarge"))
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.pass(200)
        run.picture(key: true)
        run.picture()
        run.pass(50)
        XCTAssertEqual(run.taken().suffix(5), ArraySlice(whole(9)))
        XCTAssertFalse(run.assembler.needsKeyPicture)
    }

    /// What comes of pictures that were let go stays away, so that none ends
    /// twice.
    func testTheRestOfPicturesThatWereLetGo() {
        var limits = ARDLimits.standard
        limits.unfinishedBytes = 20_000
        var run = started(limits: limits)
        let second = run.maker.picture()
        run.send(second.filter { $0.place != 3 })
        while !run.words.contains("tooLarge") { run.send(run.maker.picture().filter { $0.place != 3 }) }
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2", "2 broken", "tooLarge"])
        run.send(second.filter { $0.place == 3 })
        XCTAssertEqual(run.taken(), [])
    }

    /// The first key strip becomes whole together with a large strip behind
    /// it, and both are too much. Nothing leaves then before the next one.
    func testTheFirstKeyStripIsLetGo() {
        var limits = ARDLimits.standard
        limits.unfinishedBytes = 8_000
        var run = Run(limits: limits)
        let key = run.maker.picture(key: true).filter { $0.place == 0 }
        let next = run.maker.picture(sizes: [[7_000], [100], [100], [100]])
        // The packets behind the hole all come out at once.
        run.send(key.filter { $0.packet.header.sequence != key[1].packet.header.sequence })
        run.send(next.filter { $0.place == 0 })
        run.send([key[1]])
        run.send(next.filter { $0.place != 0 })
        run.picture()
        run.pass(200)
        XCTAssertEqual(run.words.first, "tooLarge")
        XCTAssertEqual(run.taken().filter { $0.contains(".") }, [])
        XCTAssertTrue(run.assembler.needsKeyPicture)
        run.picture(key: true)
        XCTAssertEqual(run.taken(), whole(3, key: true))
    }

    /// Strips that wait for their key strip, whole or not, make room for it.
    func testAKeyStripBehindTooManyBytes() {
        for isWhole in [false, true] {
            var limits = ARDLimits.standard
            limits.unfinishedBytes = 20_000
            var run = Run(limits: limits)
            let packets = run.maker.picture(key: true, sizes: [[6_000], [6_000], [6_000], [6_000]])
            run.send(packets.filter { $0.place != 0 && (isWhole || !$0.packet.header.marker) })
            XCTAssertEqual(run.taken(), [])
            run.send(packets.filter { $0.place == 0 })
            XCTAssertEqual(run.taken().prefix(2), ["tooLarge", "0.0k"], "whole: \(isWhole)")
        }
    }

    /// Strips without a place are no way around the limits: before the first
    /// key picture, with no time going by.
    func testTooManyStripsWithoutAPlace() {
        var run = Run()
        var most = 0
        for _ in 0..<100 {
            run.send(run.maker.picture())
            most = max(most, run.assembler.bytesHeld)
        }
        XCTAssertLessThanOrEqual(most, 9 * 4 * 1_600)
        XCTAssertEqual(run.taken(), ["noKeyPicture"])
        run.pass(200)
        XCTAssertEqual(run.assembler.bytesHeld, 0)
    }

    /// Row 66: what is too large or too much is dropped, and the rest is
    /// used.
    func testParameterSetsBeyondTheirLimits() {
        func types(_ extra: [[UInt8]], _ limits: ARDLimits) -> [UInt8] {
            var maker = VideoMaker()
            let made = maker.picture(key: true, sizes: [[50], [50], [50], [50]])
            var packets = made.filter { $0.place == 0 }.map(\.packet)
            let sets = (VideoMaker.sets + extra).flatMap { [UInt8($0.count >> 8), UInt8($0.count & 0xff)] + $0 }
            packets[0] = VideoMaker.packet([48 << 1, 1, 3, 0xe8] + sets, marker: false,
                                           sequence: packets[0].header.sequence, timeStamp: packets[0].header.timeStamp,
                                           source: packets[0].header.source)
            var assembler = PictureAssembler(limits: limits)
            for packet in packets {
                for case .strip(let strip) in assembler.receive(packet, at: 0) { return strip.units.map(\.type) }
            }
            return []
        }
        let set = VideoMaker.sets[2]
        XCTAssertEqual(types([set + [1]], .standard), [32, 33, 34, 34, 20])
        var limits = ARDLimits.standard
        limits.parameterSetBytes = 20
        XCTAssertEqual(types([set + [1]], limits), [32, 33, 34, 20])
        XCTAssertEqual(types(Array(repeating: set, count: 20), .standard).count, 17)
        // Without all three it is no beginning.
        limits.parameterSetBytes = 19
        XCTAssertEqual(types([], limits), [])
    }

    func testAClockThatGoesBack() {
        var run = started()
        run.send(run.maker.picture().dropLast())
        run.time = 0
        run.take(run.assembler.expire(at: 0))
        XCTAssertEqual(run.taken(), ["2.0", "2.1", "2.2"])
        run.take(run.assembler.expire(at: .max))
        XCTAssertEqual(run.taken(), ["unfinished", "2 broken"])
    }
}
