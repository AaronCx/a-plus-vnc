import CoreVideo
import RemoteCore
import VideoToolbox
import XCTest
@testable import PlusARD

/// The rules of the strip decoder (docs/protocol/ard.md 24.2, 24.3, 25.4 and
/// 32.4), with a decoder that does what the test says. Nothing here needs
/// video hardware, so all of it runs on every machine.
final class StripDecoderTests: XCTestCase {
    // MARK: Whole pictures

    func testFourStripsMakeOnePicture() throws {
        let run = StripRun()
        run.send(7, key: true)
        run.settle()
        XCTAssertEqual(run.script.tags, (0..<4).map { StripRun.tag(7, $0) }, "one decoder, in decoding order")
        XCTAssertEqual(run.script.opened, [32], "one session")
        run.script.finish()
        run.script.finish()
        run.script.finish()
        XCTAssertEqual(run.told, [], "three strips are no picture")
        run.script.finish()
        let picture = try XCTUnwrap(run.pictures.first)
        XCTAssertEqual(run.told, ["picture 7"])
        XCTAssertEqual(picture.pixelWidth, 128)
        XCTAssertEqual(picture.pixelHeight, 128)
        XCTAssertEqual(picture.strips.map(\.firstRow), [0, 32, 64, 96])
        XCTAssertEqual(picture.strips.map(\.rowCount), [32, 32, 32, 32])
        XCTAssertEqual(picture.matrix, .itu709)
        XCTAssertTrue(picture.isFullRange)
        XCTAssertEqual(picture.arrivalTime, 70e-9, accuracy: 1e-12, "the first strip's arrival, in seconds")
    }

    /// The age of a picture is that of its first strip, whichever place that
    /// had and in whatever order the strips are given.
    func testThePictureHasTheEarliestArrival() {
        for arrivals in [[40, 10, 30, 20], [10, 20, 30, 40], [40, 30, 20, 10]] as [[UInt64]] {
            let run = StripRun()
            run.answerAtOnce()
            for (place, arrival) in arrivals.enumerated() {
                run.decoder.decode(StripDecoder.Strip(
                    units: (place == 0 ? CarriedStrips.small.sets : []) + [[place == 0 ? 0x28 : 0x02, 1, 0]],
                    place: place, timeStamp: 1, arrival: arrival * 1_000_000_000
                ))
            }
            XCTAssertEqual(run.pictures.map(\.arrivalTime), [10], "\(arrivals)")
        }
    }

    /// The strips may come in any order of their places, and each goes where
    /// its place is.
    func testAStripGoesToItsPlace() throws {
        let run = StripRun()
        run.send(1, [0, 3, 1, 2], key: true)
        run.settle()
        var made: [UInt8: CVPixelBuffer] = [:]
        run.script.finishAll { given in
            let result = ScriptedDecoder.pixels(given)
            if case .pixels(let pixels) = result { made[given.tag] = pixels }
            return result
        }
        let strips = try XCTUnwrap(run.pictures.first).strips
        for place in 0..<4 {
            XCTAssertTrue(strips[place].pixels === made[StripRun.tag(1, place)], "place \(place)")
        }
    }

    func testThePicturesComeInTheirOrder() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        for picture in 2...20 { run.send(picture) }
        XCTAssertEqual(run.told, (1...20).map { "picture \($0)" })
        XCTAssertEqual(run.script.opened.count, 1)
    }

    /// While a strip is missing the last whole picture stays: the one with
    /// the hole is not shown, and the next whole one follows. Whether the
    /// strip was lost is for the receiver to say.
    func testAPictureWithAHoleIsNotShown() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.send(2, [0, 1, 3])
        run.send(3)
        XCTAssertEqual(run.told, ["picture 1", "picture 3"])
    }

    /// The Mac left strips out, and the receiver says so: the picture is told
    /// with the old rows there, whether its strips are out of the decoder by
    /// then or not. The old rows are those of the picture told before, which may
    /// have had older ones itself.
    func testAPictureWithOldRows() throws {
        for isSlow in [false, true] {
            let run = StripRun()
            var made: [UInt8: CVPixelBuffer] = [:]
            func finish() {
                run.settle()
                while run.script.inside > 0 {
                    run.script.finish(0) { given in
                        let result = ScriptedDecoder.pixels(given)
                        if case .pixels(let pixels) = result { made[given.tag] = pixels }
                        return result
                    }
                    run.settle()
                }
            }
            let rounds: [(places: [Int], leftOut: [Int])] = [
                ([0, 1, 2, 3], []), ([0, 1, 3], [2]), ([0, 1], [2, 3]), ([0, 1, 2, 3], []),
            ]
            for (picture, round) in zip(1..., rounds) {
                run.send(picture, round.places, key: picture == 1)
                if !isSlow { finish() }
                if !round.leftOut.isEmpty { run.leaveOut(picture, round.leftOut) }
            }
            finish()
            XCTAssertEqual(run.told, (1...4).map { "picture \($0)" })
            // By place, the picture that its rows are of.
            let sources = [[1, 1, 1, 1], [2, 2, 1, 2], [3, 3, 1, 2], [4, 4, 4, 4]]
            for (picture, sources) in zip(run.pictures, sources) {
                XCTAssertEqual(picture.strips.count, 4)
                for (place, source) in sources.enumerated() {
                    XCTAssertTrue(picture.strips[place].pixels === made[StripRun.tag(source, place)],
                                  "picture \(picture.timeStamp), place \(place)")
                }
            }
        }
    }

    /// Right at the start there are no old rows, and none that fit behind a new
    /// size.
    func testNoOldRowsToShow() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, [0, 1, 2], key: true)
        run.leaveOut(1, [3])
        XCTAssertEqual(run.told, [])
        run.send(2)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.pass(milliseconds: 300)
        run.send(3, [0, 1, 2], key: true, sets: CarriedStrips.tall.sets)
        run.leaveOut(3, [3])
        XCTAssertEqual(run.told, ["picture 2"])
        run.send(4)
        XCTAssertEqual(run.told, ["picture 2", "picture 4"])
    }

    /// Another video of the same size can be of another display, and the old
    /// one's rows have no place in it.
    func testRowsOfAnotherVideoOfTheSameSize() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 128))
        run.pass(milliseconds: 300)
        run.send(2, [0, 1, 2], key: true)
        run.leaveOut(2, [3])
        XCTAssertEqual(run.told, ["picture 1"])
        run.send(3, [2, 3])
        run.leaveOut(3, [0, 1])
        XCTAssertEqual(run.told, ["picture 1", "picture 3"])
        let (old, new) = (run.pictures[0].strips, run.pictures[1].strips)
        XCTAssertTrue(new.allSatisfy { strip in !old.contains { $0.pixels === strip.pixels } })
    }

    /// Before the first picture the Mac leaves another strip out each time. It
    /// is shown as soon as there is something for every row.
    func testTheFirstPictureOutOfTwo() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, [0, 1, 2], key: true)
        run.leaveOut(1, [3])
        run.send(2, [0, 1])
        run.leaveOut(2, [2, 3])
        XCTAssertEqual(run.told, [])
        run.send(3, [1, 3])
        run.leaveOut(3, [0, 2])
        XCTAssertEqual(run.told, ["picture 3"])
        run.send(4, [0])
        run.leaveOut(4, [1, 2, 3])
        XCTAssertEqual(run.told, ["picture 3", "picture 4"])
        let (first, second) = (run.pictures[0].strips, run.pictures[1].strips)
        XCTAssertEqual((0..<4).map { first[$0].pixels === second[$0].pixels }, [false, true, true, true])
    }

    /// A strip that the decoder refuses is no strip that was left out.
    func testAPictureWithOldRowsAndAnError() {
        let run = StripRun()
        run.answerAtOnce { $0.tag == StripRun.tag(2, 1) ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        run.send(1, key: true)
        run.send(2, [0, 1, 2])
        run.leaveOut(2, [3])
        // Nor is one meant that belongs to another picture.
        run.leaveOut(7, [3])
        run.send(3, [0, 1, 2])
        run.leaveOut(2, [3])
        run.send(4)
        XCTAssertEqual(run.told, ["picture 1", "key decoder(-12909)", "picture 4"])
    }

    /// A strip that never came cannot be called unreadable: how long that may
    /// go on is the receiver's to say, which knows the packets (row 68).
    /// Nothing piles up here meanwhile. Nor does it add to the time of a strip
    /// that did fail.
    func testPicturesWithAHoleAreNotUnreadable() {
        for hasError in [false, true] {
            let run = StripRun()
            run.answerAtOnce { hasError && $0.tag == StripRun.tag(2, 0) ? .failed(-12909) : ScriptedDecoder.pixels($0) }
            run.send(1, key: true)
            for picture in 2...60 {
                run.pass(milliseconds: 50)
                run.send(picture, [0, 1, 2])
                XCTAssertLessThanOrEqual(run.decoder.queue.sync { run.decoder.assumeIsolated { $0.openPictures } }, 1)
            }
            run.send(61, key: true)
            XCTAssertEqual(run.told, ["picture 1"] + (hasError ? ["key decoder(-12909)"] : []) + ["picture 61"])
        }
    }

    /// The system may answer in another order than it was asked. A picture
    /// that a later one has overtaken is not shown after it.
    func testAPictureThatWasOvertakenIsLetGo() {
        let run = StripRun()
        run.send(1, key: true)
        run.send(2)
        run.settle()
        for _ in 0..<4 { run.script.finish(4) }
        XCTAssertEqual(run.told, ["picture 2"])
        run.script.finishAll()
        XCTAssertEqual(run.told, ["picture 2"])
        run.send(3)
        run.settle()
        run.script.finishAll()
        XCTAssertEqual(run.told, ["picture 2", "picture 3"])
    }

    /// A place that comes twice under one time stamp begins another picture,
    /// because no picture has a place twice.
    func testAPlaceThatComesTwiceBeginsAnotherPicture() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.send(1)
        run.send(2, [0, 1])
        run.send(2)
        XCTAssertEqual(run.told, ["picture 1", "picture 1", "picture 2"])
    }

    // MARK: Strips and the picture's size (24.2, 24.3)

    /// The rows a strip shows, its padding, and how many strips there are.
    func testHowStripsLieInThePicture() throws {
        let mac = CarriedStrips.macSizes.map(\.sets)
        let cases: [(sets: [[UInt8]], width: Int, height: Int, first: [Int], rows: [Int])] = [
            // The three sizes a Mac was seen to send: the strips stand under
            // each other at their full height, and what is too much hangs
            // over the lower edge.
            (mac[0], 3_840, 2_160, [0, 544, 1_088, 1_632], [544, 544, 544, 528]),
            (mac[1], 2_880, 1_800, [0, 464, 928, 1_392], [464, 464, 464, 408]),
            (mac[2], 2_000, 1_408, [0, 352, 704, 1_056], [352, 352, 352, 352]),
            // Strips of 32 rows and of 48.
            (CarriedStrips.small.sets, 128, 128, [0, 32, 64, 96], [32, 32, 32, 32]),
            (CarriedStrips.small.sets, 128, 125, [0, 32, 64, 96], [32, 32, 32, 29]),
            (CarriedStrips.small.sets, 128, 97, [0, 32, 64, 96], [32, 32, 32, 1]),
            (CarriedStrips.tall.sets, 128, 180, [0, 48, 96, 144], [48, 48, 48, 36]),
        ]
        for (sets, width, height, first, rows) in cases {
            let run = StripRun(width: width, height: height)
            run.answerAtOnce()
            run.send(1, key: true, sets: sets)
            let picture = try XCTUnwrap(run.pictures.first, "height \(height)")
            XCTAssertEqual(picture.pixelHeight, height)
            XCTAssertEqual(picture.strips.map(\.firstRow), first, "height \(height)")
            XCTAssertEqual(picture.strips.map(\.rowCount), rows, "height \(height)")
        }
    }

    /// The strips 1 to 3 beside a key picture are no key pictures, have the
    /// parameter sets in front all the same, and refer to strip 0: all four go
    /// through one session, in order, also when a key picture comes again.
    func testAKeyPictureAsAMacSendsIt() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.send(2)
        run.send(3, key: true)
        XCTAssertEqual(run.told, ["picture 1", "picture 2", "picture 3"])
        XCTAssertEqual(run.script.tags, (4..<16).map { UInt8($0) })
        XCTAssertEqual(run.script.opened, [32])
        XCTAssertEqual(Set(run.script.sessions), [0])
    }

    /// As many strips as it takes to cover the picture.
    func testAPictureOfFewerStrips() throws {
        for (height, count) in [(32, 1), (33, 2), (64, 2), (96, 3), (128, 4)] {
            let run = StripRun(height: height)
            run.answerAtOnce()
            run.send(1, Array(0..<count), key: true)
            XCTAssertEqual(run.pictures.first?.strips.count, count, "\(height) rows")
        }
    }

    /// Row 67. Strips that cannot be the picture of the layout end video
    /// before a decoder is made for them.
    func testStripsOfTheWrongSizeEndVideo() {
        for (width, height) in [(128, 129), (128, 2_000), (127, 128), (130, 128), (128, 0), (128, -4)] {
            let run = StripRun(width: width, height: height)
            run.send(1, key: true)
            run.send(2)
            XCTAssertEqual(run.told, ["failed wrongSize(width: 128, height: 32)"], "\(width) by \(height)")
            XCTAssertEqual(run.script.opened, [], "no decoder for it")
        }
        var limits = ARDLimits.standard
        limits.stripPaddingRows = 15
        let run = StripRun(height: 128, limits: limits)
        run.send(1, key: true, sets: CarriedStrips.tall.sets)
        XCTAssertEqual(run.script.opened, [48], "three strips of 48 rows, 5 more each than a third")
        let high = StripRun(height: 64, limits: limits)
        high.send(1, key: true, sets: CarriedStrips.tall.sets)
        XCTAssertEqual(high.told, ["failed wrongSize(width: 128, height: 48)"], "16 more than a half")
    }

    /// A place the picture has not got, from a source nobody asked for.
    func testAPlaceOutsideThePictureIsLetGo() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.send(2, [4, -1])
        run.send(3)
        XCTAssertEqual(run.told, ["picture 1", "key unfitting", "key unfitting", "picture 3"])
    }

    /// The host's stream says one size and the decoder gives out a smaller
    /// one: no picture is made of it.
    func testPixelsThatAreTooSmallMakeNoPicture() {
        let run = StripRun()
        run.answerAtOnce { _ in ScriptedDecoder.pixels(width: 128, height: 30) }
        run.send(1, key: true)
        XCTAssertEqual(run.told, ["key unfitting"])
    }

    // MARK: What waits (row 69)

    func testAtMostEightStripsAreInTheDecoder() {
        let run = StripRun()
        run.send(1, key: true)
        for picture in 2...5 { run.send(picture) }
        run.settle()
        XCTAssertEqual(run.script.inside, 8)
        XCTAssertEqual(run.script.tags.count, 8)
        run.script.finish()
        run.settle()
        XCTAssertEqual(run.script.inside, 8, "the next goes in when one comes out")
        XCTAssertEqual(run.script.tags.count, 9)
        while run.script.inside > 0 {
            run.script.finish()
            run.settle()
        }
        XCTAssertEqual(run.script.mostInside, 8)
        XCTAssertEqual(run.script.tags, (4..<24).map { UInt8($0) }, "nothing left out, in order")
        XCTAssertEqual(run.told, (1...5).map { "picture \($0)" })
    }

    /// A mark that a short test reaches.
    private static let few: ARDLimits = {
        var limits = ARDLimits.standard
        limits.stripsWaiting = 64
        return limits
    }()

    /// Behind a pause of the line everything comes at once, a second of it here.
    /// A decoder with a little to spare gets through, and nobody asks for a key
    /// picture (33.17).
    func testABurstOfASecondIsDecoded() {
        let run = StripRun()
        run.send(0, key: true)
        run.script.finishAll()
        for picture in 1...60 { run.send(picture) }
        // It gives back 270 strips in a second, and 240 more come in it.
        var (sent, given) = (60, 0)
        for step in 1...1_500 {
            run.pass(milliseconds: 1)
            if step % 17 == 0 {
                sent += 1
                run.send(sent)
            }
            while given < step * 270 / 1_000, run.script.inside > 0 {
                run.script.finish()
                run.settle()
                given += 1
            }
        }
        // The rest one after the other as well. Answered at once, new strips could
        // overtake these when this thread is held up, and a real decoder gives
        // them back in order.
        while run.script.inside > 0 {
            run.script.finish()
            run.settle()
        }
        XCTAssertEqual(run.told, (0...sent).map { "picture \($0)" })
    }

    /// One that does not get through is found by the time that a strip has
    /// waited. A pause in which no strip comes hardly counts: the client may not
    /// have run, and then the decoder had no turn either.
    func testAStripThatWaitedForTooLong() {
        for pause in [0, 60_000] as [UInt64] {
            let run = StripRun()
            run.send(0, key: true)
            run.script.finishAll()
            for picture in 1...12 {
                run.pass(milliseconds: 17)
                run.send(picture)
            }
            run.pass(milliseconds: pause)
            var last = 12
            while !run.told.contains("key fellBehind"), last < 100 {
                last += 1
                run.pass(milliseconds: 17)
                run.send(last)
            }
            // Two pictures are inside, so the third has waited longest.
            XCTAssertEqual(last, pause == 0 ? 62 : 48, accuracy: 1, "a pause of \(pause) ms")
        }
    }

    /// Beyond the marks the newest key picture that waits is where decoding
    /// goes on: nothing is asked for, and what was skipped is just not shown.
    func testWhatWaitsIsLetGoUpToTheNewestKeyPicture() {
        let run = StripRun(limits: Self.few)
        run.send(1, key: true)
        run.send(2)
        for picture in 3...10 { run.send(picture, key: picture == 5 || picture == 9) }
        run.settle()
        run.forget()
        for picture in 11...19 { run.send(picture) }
        run.settle()
        XCTAssertEqual(run.script.inside, 8)
        while run.script.inside > 0 {
            run.script.finish()
            run.settle()
        }
        XCTAssertEqual(run.told, ["picture 1", "picture 2"] + (9...19).map { "picture \($0)" })
    }

    /// The picture of which some strips were let go is not missing anything:
    /// no key picture is asked for, because the next one is there already.
    func testAPictureCutShortByFallingBehindAsksForNothing() {
        let run = StripRun(limits: Self.few)
        run.send(1, key: true)
        for picture in 2...8 { run.send(picture) }
        // Two of picture 3's strips go in, and two wait.
        run.script.finish()
        run.script.finish()
        run.settle()
        XCTAssertEqual(run.script.tags.last, StripRun.tag(3, 1))
        run.send(9, key: true)
        for picture in 10...19 { run.send(picture) }
        XCTAssertFalse(run.script.tags.contains(StripRun.tag(3, 2)))
        while run.script.inside > 0 {
            run.script.finish()
            run.settle()
        }
        XCTAssertEqual(run.told, ["picture 1", "picture 2"] + (9...19).map { "picture \($0)" })
    }

    /// Without one, everything is let go until the host sends one.
    func testWithNoKeyPictureAllIsLetGoAndOneIsAskedFor() {
        let run = StripRun(limits: Self.few)
        run.send(1, key: true)
        for picture in 2...18 { run.send(picture) }
        run.settle()
        XCTAssertEqual(run.told, [], "8 inside and 64 waiting are within the marks")
        run.send(19)
        XCTAssertEqual(run.told, Array(repeating: "key fellBehind", count: 4), "every strip of it asks")
        run.forget()
        run.answerAtOnce()
        run.script.finishAll()
        run.settle()
        run.send(20)
        run.send(21, key: true)
        run.send(22)
        XCTAssertEqual(run.told, ["picture 1", "picture 2"] + Array(repeating: "key fellBehind", count: 4)
            + ["picture 21", "picture 22"])
        XCTAssertFalse(run.script.tags.contains(StripRun.tag(20, 0)), "nothing that cannot be decoded is tried")
    }

    /// Parameter sets hold for what comes after them, also when the strip
    /// that brought them is let go.
    func testSetsAreTakenFromStripsThatAreLetGo() {
        let run = StripRun(limits: Self.few)
        run.send(1, key: true)
        for picture in 2...19 { run.send(picture) }
        run.answerAtOnce()
        run.script.finishAll()
        run.pass(milliseconds: 250)
        run.forget()
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.decoder.decode(StripDecoder.Strip(units: CarriedStrips.tall.sets, place: 0, timeStamp: 20, arrival: 0))
        run.send(21, key: true, sets: [])
        XCTAssertEqual(run.told, ["key fellBehind", "picture 21"])
        XCTAssertEqual(run.pictures.last?.pixelHeight, 192)
    }

    /// The bytes have a mark of their own: strips can be 4 MiB each.
    func testTheBytesThatWaitAreBoundedToo() {
        var limits = ARDLimits.standard
        limits.stripBytesWaiting = 10_000
        let run = StripRun(limits: limits)
        run.send(1, key: true, padding: 1_000)
        run.send(2, padding: 1_000)
        run.send(3, padding: 1_000)
        run.send(4, padding: 1_000)
        XCTAssertEqual(run.told, [])
        run.send(5, padding: 1_000)
        XCTAssertEqual(run.told.first, "key fellBehind")
    }

    /// When the key picture is the oldest strip that waits, nothing is before
    /// it that could be let go, and the marks hold all the same. So they do
    /// when it is too much by itself.
    func testTheMarksHoldBehindAKeyPictureThatWaits() {
        let run = StripRun(limits: Self.few)
        run.send(1, key: true)
        run.send(2)
        run.send(3, key: true)
        for picture in 4...18 { run.send(picture) }
        XCTAssertEqual(run.told, [], "8 inside and 64 waiting are within the marks")
        run.send(19)
        XCTAssertEqual(run.told, Array(repeating: "key fellBehind", count: 4))
        run.forget()
        run.answerAtOnce()
        run.script.finishAll()
        run.send(20, key: true)
        XCTAssertEqual(run.told, ["picture 1", "picture 2", "picture 20"])
        XCTAssertEqual(run.script.tags, ([1, 2, 20] as [Int]).flatMap { picture in
            (0..<4).map { StripRun.tag(picture, $0) }
        }, "nothing of what waited is tried")

        var limits = ARDLimits.standard
        limits.stripBytesWaiting = 10_000
        let heavy = StripRun(limits: limits)
        heavy.send(1, key: true)
        for picture in 2...3 { heavy.send(picture) }
        heavy.send(4, [0], key: true, padding: 10_000)
        XCTAssertEqual(heavy.told, ["key fellBehind"])
    }

    /// A decoder that takes strips and gives none back. As long as key
    /// pictures come there is always a newer one to go on at and nothing to
    /// ask for, and the last picture would stand for good without a word.
    /// Falling behind is trouble all the same (row 68), so that ends, as it
    /// does when no key picture comes.
    func testADecoderThatNeverAnswersEndsVideo() {
        for keyEvery in [15, 1_000] {
            let run = StripRun()
            run.answerAtOnce()
            run.send(0, key: true)
            run.settle()
            run.script.answer(nil)
            // Four seconds at 60 pictures a second.
            for picture in 1...240 {
                run.pass(milliseconds: 17)
                run.send(picture, key: picture % keyEvery == 0)
            }
            XCTAssertEqual(run.told.filter { $0 != "key fellBehind" },
                           ["picture 0", "failed unreadable(PlusARD.StripDecoder.Trouble.fellBehind)"],
                           "a key picture every \(keyEvery)")
            XCTAssertEqual(run.told.contains("key fellBehind"), keyEvery == 1_000, "asked for only when none is there")
            XCTAssertEqual(run.script.ended, [0], "the decoder is let go")
        }
    }

    /// A phone that is too slow for the stream is no such decoder. It gets
    /// through a quarter of the strips, and once through none for a second
    /// and a half: it falls behind again and again, and each whole picture in
    /// between begins the time anew. When it is fast again, it is as if
    /// nothing had been.
    func testADecoderThatIsOnlyTooSlowGoesOn() {
        // Key pictures that come by themselves, and one that comes half a
        // second after it was asked for.
        for comeByThemselves in [true, false] {
            let run = StripRun()
            var keyPicture: Int? = 0
            var toldBefore = 0
            for picture in 0..<900 {
                if picture == 800 {
                    run.answerAtOnce()
                    run.script.finishAll()
                }
                let isKey = comeByThemselves ? picture % 15 == 0 : picture == keyPicture
                run.send(picture, key: isKey)
                if isKey { keyPicture = nil }
                if !(300..<390).contains(picture), run.script.inside > 0 { run.script.finish() }
                let told = run.told
                if told[toldBefore...].contains("key fellBehind") { keyPicture = keyPicture ?? picture + 30 }
                toldBefore = told.count
                run.pass(milliseconds: 17)
            }
            let told = run.told
            XCTAssertFalse(told.contains { $0.hasPrefix("failed") }, "\(told.last ?? "")")
            XCTAssertEqual(Set(told.filter { !$0.hasPrefix("picture") }), comeByThemselves ? [] : ["key fellBehind"])
            let shown = run.pictures.map { Int($0.timeStamp) }
            XCTAssertLessThan(shown.filter { $0 < 800 }.count, 400, "it was too slow")
            XCTAssertEqual(shown.suffix(50), Array(850..<900), "every one of the last")
        }
    }

    // MARK: Parameter sets (25.1, row 66)

    func testStripsBeforeTheParameterSetsAskForAKeyPicture() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, [2, 3])
        XCTAssertEqual(run.told, ["key noFormat", "key noFormat"])
        XCTAssertEqual(run.script.opened, [])
        run.send(2, key: true)
        XCTAssertEqual(run.told.last, "picture 2")
    }

    /// The sets go into the description and not into the sample, and the same
    /// sets again make no new session.
    func testTheSetsAreTakenOutAndMayComeAgain() {
        let run = StripRun()
        run.answerAtOnce()
        for picture in 1...4 { run.send(picture, key: true) }
        XCTAssertEqual(run.told, (1...4).map { "picture \($0)" })
        XCTAssertEqual(run.script.tags, (4..<20).map { UInt8($0) }, "the first unit of each sample is the picture's")
        XCTAssertEqual(run.script.opened, [32])
    }

    /// A strip with nothing but sets has nothing to decode, and what it
    /// brought is there for the next one.
    func testSetsMayComeAlone() {
        let run = StripRun()
        run.answerAtOnce()
        for set in CarriedStrips.small.sets {
            run.decoder.decode(StripDecoder.Strip(units: [set], place: 0, timeStamp: 1, arrival: 0))
        }
        XCTAssertEqual(run.told, [])
        run.send(1)
        XCTAssertEqual(run.told, ["picture 1"])
    }

    /// Units without a header, and strips without a unit, are nothing.
    func testUnitsTooShortToHaveAHeader() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        for units in [[], [[]], [[0x02]], [[], [0x26]]] as [[[UInt8]]] {
            run.decoder.decode(StripDecoder.Strip(units: units, place: 0, timeStamp: 2, arrival: 0))
        }
        run.send(3)
        XCTAssertEqual(run.told, ["picture 1", "picture 3"])
    }

    func testTheBoundsOfParameterSets() {
        let limits = ARDLimits.standard
        let sets = CarriedStrips.small.sets
        var taken = ParameterSets()
        XCTAssertTrue(taken.take([sets[2], sets[0]], limits: limits))
        XCTAssertNil(taken.whole, "one type is missing")
        XCTAssertTrue(taken.take([sets[1]], limits: limits))
        XCTAssertEqual(taken.whole, sets, "in the order of their types")
        XCTAssertFalse(taken.take(sets, limits: limits), "nothing new")

        let long = sets[1] + [UInt8](repeating: 1, count: limits.parameterSetBytes)
        XCTAssertFalse(taken.take([long], limits: limits), "too long")
        XCTAssertEqual(taken.whole, sets)
        let many = Array(repeating: sets[2], count: limits.parameterSetsKept - 2)
        XCTAssertTrue(taken.take(many, limits: limits), "16 in all")
        XCTAssertFalse(taken.take(many + [sets[2]], limits: limits), "17 in all")
        XCTAssertEqual(taken.whole?.count, limits.parameterSetsKept)
    }

    /// Sets the system can make nothing of: the last ones do not hold any
    /// more either, because what follows was made for the new ones.
    func testSetsThatCannotBeRead() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.send(2, key: true, sets: [[0x40, 1], [0x42, 1], [0x44, 1]])
        XCTAssertEqual(run.told, ["picture 1"] + Array(repeating: "key noFormat", count: 4))
        run.pass(milliseconds: 250)
        run.send(3, key: true)
        XCTAssertEqual(run.told.last, "picture 3")
        XCTAssertEqual(run.script.opened, [32], "the session is still good for them")
    }

    // MARK: A new size

    func testANewSizeGetsANewSession() throws {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.send(2)
        run.pass(milliseconds: 300)
        run.send(3, key: true, sets: CarriedStrips.tall.sets)
        run.send(4)
        XCTAssertEqual(run.told, ["picture 1", "picture 2", "picture 3", "picture 4"])
        XCTAssertEqual(run.pictures.map(\.pixelHeight), [128, 128, 192, 192],
                       "the size holds from the next parameter sets on")
        XCTAssertEqual(run.script.opened, [32, 48])
        XCTAssertEqual(run.script.ended, [0], "the old one is ended")
        XCTAssertEqual(run.script.sessions, [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1])
    }

    /// A key picture that was asked for before the change is still on its way
    /// by UDP when the layout has come by TCP. Its sets are the old ones, or
    /// others for the old size: neither is the new stream.
    func testAnOldKeyPictureAfterTheNewSize() {
        let old = [CarriedStrips.small.sets, CarriedStrips.small.sets + [CarriedStrips.small.sets[2] + [0]]]
        for (index, sets) in old.enumerated() {
            let run = StripRun()
            run.script.acceptAnything()
            run.answerAtOnce()
            run.send(1, key: true)
            run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
            run.pass(milliseconds: 300)
            run.send(2, key: true, sets: sets)
            run.send(3)
            run.pass(milliseconds: 300)
            run.send(4, key: true, sets: CarriedStrips.tall.sets)
            run.send(5)
            XCTAssertEqual(run.told, (1...5).map { "picture \($0)" }, "sets \(index)")
            XCTAssertEqual(run.pictures.map(\.pixelHeight), [128, 128, 128, 192, 192], "sets \(index)")
        }
    }

    /// What still waits for the decoder when a size is named came before it.
    /// An old key picture among it keeps the old size, although its strips
    /// would make up the new one too.
    func testWhatWaitsWhenASizeIsNamedHasTheOldOne() {
        let run = StripRun(height: 192)
        let sets = CarriedStrips.tall.sets
        run.send(1, key: true, sets: sets)
        run.send(2)
        run.send(3, key: true, sets: sets)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 180))
        run.send(4, key: true, sets: sets)
        run.send(5)
        while run.script.inside > 0 {
            run.script.finish()
            run.settle()
        }
        XCTAssertEqual(run.told, (1...5).map { "picture \($0)" })
        XCTAssertEqual(run.pictures.map(\.pixelHeight), [192, 192, 192, 180, 180])

        // The strip behind which it was named is let go, and it holds.
        let behind = StripRun(height: 192, limits: Self.few)
        behind.send(1, key: true, sets: sets)
        behind.send(2)
        behind.decoder.expect(size: RemotePixelSize(width: 128, height: 180))
        for picture in 3...19 { behind.send(picture, key: picture == 3 || picture == 18, sets: sets) }
        while behind.script.inside > 0 {
            behind.script.finish()
            behind.settle()
        }
        XCTAssertEqual(behind.told, [1, 2, 18, 19].map { "picture \($0)" })
        XCTAssertEqual(behind.pictures.map(\.pixelHeight), [192, 192, 180, 180])
    }

    /// Sets that fit neither size end video, also while a new one is due.
    func testSetsThatFitNeitherSizeEndVideo() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.send(2, key: true, sets: CarriedStrips.macSizes[0].sets)
        XCTAssertEqual(run.told, ["picture 1", "failed wrongSize(width: 3840, height: 544)"])
    }

    /// Strips of two sizes never make one picture, whatever their time stamp
    /// says.
    func testANewSizeInTheMiddleOfAPicture() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.pass(milliseconds: 300)
        run.send(2, [0, 1])
        run.send(2, [2, 3], key: true, sets: CarriedStrips.tall.sets)
        run.send(3)
        XCTAssertEqual(run.told, ["picture 1", "picture 3"])
    }

    /// The same strips can show another number of rows.
    func testANewSizeWithTheSameStrips() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 120))
        run.send(2)
        run.send(3, key: true)
        XCTAssertEqual(run.pictures.map(\.pixelHeight), [128, 128, 120])
        XCTAssertEqual(run.script.opened, [32], "one session does for both")
    }

    /// A session that says it can go on with other sets is kept.
    func testASessionThatTakesTheNewFormatIsKept() {
        let run = StripRun()
        run.script.acceptAnything()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.pass(milliseconds: 300)
        run.send(2, key: true, sets: CarriedStrips.tall.sets)
        XCTAssertEqual(run.pictures.map(\.pixelHeight), [128, 192])
        XCTAssertEqual(run.script.opened, [32])
    }

    /// The pause between sessions is none between sets: where the session goes
    /// on with them, every key picture is shown, however soon it comes.
    func testNewSetsForTheSameSessionNeedNoPause() {
        let run = StripRun()
        run.script.acceptAnything()
        run.answerAtOnce()
        let sets = [CarriedStrips.small.sets, CarriedStrips.small.sets + [CarriedStrips.small.sets[2] + [0]]]
        for picture in 1...8 {
            run.send(picture, key: true, sets: sets[picture % 2])
            run.pass(milliseconds: 240)
        }
        XCTAssertEqual(run.told, (1...8).map { "picture \($0)" })
        XCTAssertEqual(run.script.opened, [32])
    }

    /// A host that changes its sets all the time does not get a new session
    /// for each.
    func testSessionsAreNotMadeInARow() {
        var limits = ARDLimits.standard
        limits.undecodedWait = 60_000_000_000
        let run = StripRun(height: 128, limits: limits)
        run.answerAtOnce()
        let sets = [CarriedStrips.tall.sets, CarriedStrips.small.sets]
        for picture in 0..<50 {
            run.send(picture, [0], key: true, sets: sets[picture % 2])
            run.pass(milliseconds: 10)
        }
        XCTAssertTrue((2...3).contains(run.script.opened.count), "\(run.script.opened.count) in half a second")
    }

    // MARK: Errors (the table of 25.4)

    func testTheTableOfErrors() {
        for status: OSStatus in [-17694, -12909, 0, -4, 305, 12345] {
            XCTAssertEqual(StripDecoder.Remedy(status), .keyPicture, "\(status)")
        }
        for status: OSStatus in [-12903, -12911, -17691] {
            XCTAssertEqual(StripDecoder.Remedy(status), .newSession(isUnavailable: false), "\(status)")
        }
        for status: OSStatus in [-12913, -12906] {
            XCTAssertEqual(StripDecoder.Remedy(status), .newSession(isUnavailable: true), "\(status)")
        }
        for status: OSStatus in [-12910, -12916] {
            XCTAssertEqual(StripDecoder.Remedy(status), .none, "\(status)")
        }
    }

    /// The first two rows and "any other": a key picture is asked for with
    /// every strip that fails, and the session is good for the next one.
    func testAnErrorAsksForAKeyPictureAndKeepsTheSession() {
        for status: OSStatus in [-17694, -12909, 0, 305] {
            let run = StripRun()
            run.answerAtOnce()
            run.send(1, key: true)
            run.settle()
            run.answerAtOnce { _ in .failed(status) }
            run.send(2)
            run.settle()
            run.answerAtOnce()
            run.send(3, key: true)
            XCTAssertEqual(run.told, ["picture 1"] + Array(repeating: "key decoder(\(status))", count: 4)
                + ["picture 3"])
            XCTAssertEqual(run.script.opened.count, 1)
        }
    }

    /// One strip fails and its picture is not shown; the other three were
    /// decoded in vain.
    func testOneStripThatFailsSpoilsItsPicture() {
        let run = StripRun()
        run.answerAtOnce { $0.tag == StripRun.tag(2, 1) ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        run.send(1, key: true)
        run.send(2)
        run.send(3)
        XCTAssertEqual(run.told, ["picture 1", "key decoder(-12909)", "picture 3"])
    }

    /// A strip that was decoded and is not handed out: what follows is
    /// sound, so nothing is asked for.
    func testAWithheldStripIsNoError() {
        let run = StripRun()
        run.answerAtOnce { $0.tag == StripRun.tag(2, 3) ? .withheld : ScriptedDecoder.pixels($0) }
        run.send(1, key: true)
        run.send(2)
        run.send(3)
        XCTAssertEqual(run.told, ["picture 1", "picture 3"])
    }

    /// Strips that are withheld again and again leave the last picture
    /// standing. Nothing would help and nothing is asked for, but it ends as
    /// other trouble does, after two seconds without a whole picture.
    func testStripsWithheldForTooLongEndVideo() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.settle()
        run.answerAtOnce { $0.tag % 4 == 3 ? .withheld : ScriptedDecoder.pixels($0) }
        for picture in 2...41 {
            run.pass(milliseconds: 50)
            run.send(picture)
        }
        XCTAssertEqual(run.told, ["picture 1"], "1,950 milliseconds are borne")
        run.pass(milliseconds: 50)
        run.send(42)
        XCTAssertEqual(run.told, ["picture 1", "failed unreadable(PlusARD.StripDecoder.Trouble.withheld)"])
        XCTAssertEqual(run.script.ended, [0])

        // One whole picture in time, and the count begins anew.
        let other = StripRun()
        other.answerAtOnce { $0.tag / 4 == 30 || $0.tag % 4 < 3 ? ScriptedDecoder.pixels($0) : .withheld }
        for picture in 1...60 {
            other.send(picture, key: picture == 1)
            other.pass(milliseconds: 50)
        }
        XCTAssertEqual(other.told, ["picture 30"])
    }

    /// A session that breaks takes everything inside with it. One new one is
    /// made, with the same description, and not before the pause is over.
    func testABrokenSessionIsReplacedOnce() {
        for status: OSStatus in [-12903, -12911, -17691] {
            let run = StripRun()
            run.send(1, key: true)
            run.send(2)
            run.settle()
            run.script.finishAll { _ in .failed(status) }
            XCTAssertEqual(run.told, Array(repeating: "key decoder(\(status))", count: 8))
            run.forget()

            run.answerAtOnce()
            run.pass(milliseconds: 200)
            run.send(3)
            XCTAssertEqual(run.told, Array(repeating: "key sessionPause", count: 4))
            XCTAssertEqual(run.script.opened, [32])
            run.forget()

            run.pass(milliseconds: 50)
            run.send(4, key: true)
            XCTAssertEqual(run.told, ["picture 4"])
            XCTAssertEqual(run.script.opened, [32, 32])
            XCTAssertEqual(run.script.ended, [0])
        }
    }

    /// Strips that come back late from the broken session bring no third
    /// one about, and one breakdown counts once, however many were inside.
    func testLateFailuresOfABrokenSessionCountOnce() {
        for status: OSStatus in [-12903, -12913] {
            let run = StripRun()
            run.send(1, key: true)
            run.send(2)
            for _ in 0..<4 { run.script.finish(0) { _ in .failed(status) } }
            run.pass(milliseconds: 250)
            run.send(3, key: true)
            XCTAssertEqual(run.script.opened.count, 2)
            for _ in 0..<4 { run.script.finish(0) { _ in .failed(status) } }
            run.pass(milliseconds: 250)
            run.send(4)
            run.script.finishAll()
            XCTAssertEqual(run.told, Array(repeating: "key decoder(\(status))", count: 8) + ["picture 3", "picture 4"])
            XCTAssertEqual(run.script.opened.count, 2)
        }
    }

    /// Making the session can fail in the same ways.
    func testASessionThatCannotBeMade() {
        let run = StripRun()
        run.script.refuse(-12911)
        run.send(1, key: true)
        XCTAssertEqual(run.told, ["key decoder(-12911)"] + Array(repeating: "key decoder(-12903)", count: 3),
                       "the three behind it find no session")
        run.answerAtOnce()
        run.pass(milliseconds: 250)
        run.send(2, key: true)
        XCTAssertEqual(run.told.last, "picture 2")
        XCTAssertEqual(run.script.opened.count, 1)

        let without = StripRun()
        without.script.refuse(-12910)
        without.send(1, key: true)
        without.send(2)
        XCTAssertEqual(without.told, ["failed cannotDecode(-12910)"], "nothing after that")
    }

    /// "No decoder found" can mean that the hardware is busy (25.4), so it is
    /// asked for twice more. When it stays so, the reason is told.
    func testADecoderThatIsNotFound() {
        let run = StripRun()
        run.script.refuse(-12906)
        run.send(1, key: true)
        run.pass(milliseconds: 250)
        run.answerAtOnce()
        run.send(2, key: true)
        XCTAssertEqual(run.told.filter { $0 != "key decoder(-12903)" }, ["key decoder(-12906)", "picture 2"])

        let without = StripRun()
        without.script.refuse(-12906, -12906, -12906)
        for picture in 1...4 {
            without.send(picture, key: true)
            without.pass(milliseconds: 250)
        }
        XCTAssertEqual(without.told.filter { $0 != "key decoder(-12903)" },
                       ["key decoder(-12906)", "key decoder(-12906)", "failed cannotDecode(-12906)"])
    }

    /// Two more tries for a decoder that is taken, then Standard. A picture
    /// in between begins the count again.
    func testADecoderThatIsNotAvailable() {
        let run = StripRun()
        for round in 1...2 {
            run.script.refuse(-12913)
            run.send(round, key: true)
            run.pass(milliseconds: 250)
        }
        run.answerAtOnce()
        run.send(3, key: true)
        // The three strips behind each find no session.
        XCTAssertEqual(run.told.filter { $0 != "key decoder(-12903)" },
                       ["key decoder(-12913)", "key decoder(-12913)", "picture 3"])
        run.forget()
        run.answerAtOnce { $0.tag % 4 == 0 ? .failed(-12913) : ScriptedDecoder.pixels($0) }
        for picture in 4...6 {
            run.pass(milliseconds: 250)
            run.send(picture, key: true)
        }
        XCTAssertEqual(run.told, ["key decoder(-12913)", "key decoder(-12913)", "failed unavailable"])
    }

    /// Row 68. Two seconds of trouble without a whole picture end video, and
    /// one picture in time begins them again.
    func testTroubleForTooLongEndsVideo() {
        let run = StripRun()
        run.answerAtOnce { (4...84).contains($0.tag) && $0.tag % 4 == 0 ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        run.send(0, key: true)
        run.send(1)
        for picture in 2...20 {
            run.pass(milliseconds: 100)
            run.send(picture)
        }
        run.pass(milliseconds: 99)
        run.send(21)
        run.send(22, key: true)
        XCTAssertEqual(run.told, ["picture 0"] + Array(repeating: "key decoder(-12909)", count: 21) + ["picture 22"],
                       "1,999 milliseconds are borne")
        run.forget()

        // Three strips of four decode, and that is not enough: no picture
        // gets whole.
        run.answerAtOnce { $0.tag % 4 == 3 ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        for picture in 23...45 {
            run.pass(milliseconds: 100)
            run.send(picture)
        }
        XCTAssertEqual(run.told, Array(repeating: "key decoder(-12909)", count: 20)
            + ["failed unreadable(PlusARD.StripDecoder.Trouble.decoder(-12909))"])
        XCTAssertEqual(run.script.ended, [0], "the decoder is let go")
    }

    /// The key picture at the start is lost. The request for another waits
    /// half a second and may have to be made in another form, so there are
    /// five seconds for the first whole picture (29.4) ...
    func testTheFirstPictureHasLonger() {
        let run = StripRun()
        run.answerAtOnce()
        for picture in 1...50 {
            run.send(picture)
            run.pass(milliseconds: 100)
        }
        XCTAssertEqual(run.told, Array(repeating: "key noFormat", count: 200), "4,900 milliseconds are borne")
        run.send(51)
        XCTAssertEqual(run.told.last, "failed unreadable(PlusARD.StripDecoder.Trouble.noFormat)")
    }

    /// ... and the same for the first one of another size (row 74): until its
    /// key picture has come, the last session makes nothing of the strips.
    func testTheFirstPictureOfANewSizeHasLonger() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.pass(milliseconds: 300)
        run.answerAtOnce { $0.height == 32 || $0.tag / 4 == 32 ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        for picture in 2...31 {
            run.send(picture)
            run.pass(milliseconds: 100)
        }
        run.send(32, key: true, sets: CarriedStrips.tall.sets)
        run.pass(milliseconds: 100)
        run.send(33, key: true, sets: CarriedStrips.tall.sets)
        XCTAssertEqual(run.told.last, "picture 33", "3,100 milliseconds are borne, also when the first one fails")
        run.forget()

        // From then on it is two seconds again.
        run.settle()
        run.answerAtOnce { $0.tag % 4 == 0 ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        for picture in 34...60 {
            run.send(picture)
            run.pass(milliseconds: 100)
        }
        XCTAssertEqual(run.told, Array(repeating: "key decoder(-12909)", count: 20)
            + ["failed unreadable(PlusARD.StripDecoder.Trouble.decoder(-12909))"])
    }

    /// The five seconds are the new stream's own: how long the old one had
    /// been in trouble does not count.
    func testTheOldStreamsTroubleIsNotTheNewOnes() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.settle()
        run.answerAtOnce { _ in .failed(-12909) }
        for picture in 2...20 {
            run.pass(milliseconds: 100)
            run.send(picture)
        }
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        for picture in 21...70 {
            run.pass(milliseconds: 100)
            run.send(picture)
        }
        XCTAssertEqual(run.told, ["picture 1"] + Array(repeating: "key decoder(-12909)", count: 69 * 4),
                       "1,800 milliseconds before it and 4,900 behind it are borne")
        run.pass(milliseconds: 100)
        run.send(71)
        XCTAssertEqual(run.told.last, "failed unreadable(PlusARD.StripDecoder.Trouble.decoder(-12909))")
    }

    /// While the screen stands still no strips come (29.4), so nothing can go
    /// wrong and nothing can get better: that time does not count. The request
    /// for the key picture may have been lost, and the next strip makes it
    /// again.
    func testAStillScreenIsNoTrouble() {
        let run = StripRun()
        run.answerAtOnce()
        run.send(1, key: true)
        run.settle()
        run.answerAtOnce { $0.tag % 4 == 0 ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        run.send(2)
        run.pass(milliseconds: 60_000)
        run.send(3)
        run.settle()
        run.answerAtOnce()
        run.send(4, key: true)
        XCTAssertEqual(run.told, ["picture 1", "key decoder(-12909)", "key decoder(-12909)", "picture 4"])
    }

    /// A screen on which something moves once in ten seconds, and a host that
    /// sends no key picture for it: a gap counts for a quarter of a second, so
    /// that this has an end too, after eight requests in vain.
    func testTroubleOnASlowScreenHasAnEnd() {
        let run = StripRun()
        run.answerAtOnce { $0.tag > 4 && $0.tag % 4 == 0 ? .failed(-12909) : ScriptedDecoder.pixels($0) }
        for picture in 1...12 {
            run.send(picture, key: picture == 1)
            run.pass(milliseconds: 10_000)
        }
        XCTAssertEqual(run.told, ["picture 1"] + Array(repeating: "key decoder(-12909)", count: 8)
            + ["failed unreadable(PlusARD.StripDecoder.Trouble.decoder(-12909))"])
    }

    // MARK: Nobody waits

    /// The caller's three calls return while the decoder is stuck in making
    /// a session.
    func testTheCallerNeverWaitsForTheDecoder() {
        let stuck = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let script = ScriptedDecoder()
        let make = script.maker
        let run = StripRun(limits: Self.few, make: { format in
            entered.signal()
            stuck.wait()
            return make(format)
        })
        run.send(1, key: true, settles: false)
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        // Now the lane is blocked. All of this is on the test's own thread.
        for picture in 2...30 { run.send(picture, settles: false) }
        run.decoder.expect(size: RemotePixelSize(width: 128, height: 192))
        run.decoder.queue.sync {}
        XCTAssertFalse(run.record.events.withLock { $0.isEmpty }, "the rules go on: it fell behind")
        run.decoder.end()
        stuck.signal()
        run.settle()
        script.finishAll()
        run.settle()
        XCTAssertEqual(script.ended, [0])
    }

    // MARK: Any order

    /// Strips, answers, errors, sizes and time in an order nobody thought
    /// of. Whatever happens, what a sink relies on holds.
    func testTheRulesInAnyOrder() {
        for seed in 0..<300 as Range<UInt64> {
            var random = SplitMix64Local(seed: seed)
            func pick(_ count: Int) -> Int { Int(random.next() % UInt64(count)) }
            let name = "StripRules:\(seed)"
            let run = StripRun()
            var made: [ObjectIdentifier: UInt8] = [:]
            // Kept, so that no two have the same address.
            var kept: [CVPixelBuffer] = []
            func answer(_ given: ScriptedDecoder.Given) -> DecodedStrip {
                switch pick(12) {
                case 0: return .failed([-12909, -17694, -12903, -12911, -12913, 0][pick(6)])
                case 1: return .withheld
                default:
                    let result = ScriptedDecoder.pixels(given)
                    if case .pixels(let pixels) = result {
                        made[ObjectIdentifier(pixels)] = given.tag
                        kept.append(pixels)
                    }
                    return result
                }
            }
            var picture = 0
            for _ in 0..<120 {
                switch pick(10) {
                case 0...4 where picture < 60:
                    picture += 1
                    let places = (0..<4).filter { _ in pick(30) > 0 }
                    run.send(picture, places, key: pick(6) == 0 || picture == 1, settles: pick(2) == 0)
                case 5: run.pass(milliseconds: UInt64(pick(120)))
                case 6: run.decoder.expect(size: RemotePixelSize(width: 128, height: 121 + pick(8)))
                default:
                    for _ in 0..<pick(9) where run.script.inside > 0 {
                        run.script.finish(pick(4) == 0 ? pick(run.script.inside) : 0, answer)
                    }
                }
            }
            run.settle()
            while run.script.inside > 0 {
                run.script.finish(0, answer)
                run.settle()
            }
            XCTAssertLessThanOrEqual(run.script.mostInside, 8, name)
            let stamps = run.pictures.map(\.timeStamp)
            XCTAssertEqual(stamps, stamps.sorted(), "\(name): never backwards")
            XCTAssertEqual(Set(stamps).count, stamps.count, "\(name): never twice")
            for shown in run.pictures {
                XCTAssertEqual(shown.strips.map { made[ObjectIdentifier($0.pixels)] },
                               (0..<4).map { StripRun.tag(Int(shown.timeStamp), $0) }, name)
            }
            let ends = run.told.enumerated().filter { $0.element.hasPrefix("failed") }.map(\.offset)
            XCTAssertTrue(ends.isEmpty || ends == [run.told.count - 1], "\(name): \(run.told)")
            XCTAssertEqual(run.decoder.queue.sync { run.decoder.assumeIsolated { $0.isEmpty } }, true, name)
        }
    }

    // MARK: The end

    /// Nothing is told after `end()`, however much is inside, and the
    /// session is ended.
    func testTheEndWithStripsInside() {
        let run = StripRun()
        run.send(1, key: true)
        for picture in 2...6 { run.send(picture) }
        run.settle()
        XCTAssertEqual(run.script.inside, 8)
        run.decoder.end()
        run.script.finishAll()
        run.send(7, key: true)
        run.decoder.end()
        XCTAssertEqual(run.told, [])
        XCTAssertEqual(run.script.ended, [0])
        XCTAssertEqual(run.script.tags.count, 8, "nothing that waited goes in")
    }

    /// Nothing is told either of what had come back from the decoder and was
    /// waiting for its turn when the end came.
    func testTheEndBeforeWhatIsOnItsWay() {
        let run = StripRun()
        run.send(1, key: true)
        let held = DispatchSemaphore(value: 0)
        run.decoder.queue.async { held.wait() }
        run.script.finishAll()
        run.decoder.end()
        held.signal()
        XCTAssertEqual(run.told, [])
    }

    /// A strip decoder that is let go without `end()` lets its session go
    /// when the last strip has come back.
    func testTheDecoderIsLetGo() {
        weak var decoder: StripDecoder?
        weak var lane: DecoderLane?
        let script: ScriptedDecoder
        do {
            let run = StripRun()
            decoder = run.decoder
            lane = run.decoder.lane
            script = run.script
            run.send(1, key: true)
            run.settle()
        }
        XCTAssertNotNil(decoder, "strips are inside")
        script.finishAll()
        for _ in 0..<1_000 where decoder != nil || lane != nil { usleep(1_000) }
        XCTAssertNil(decoder)
        XCTAssertNil(lane)
    }
}
