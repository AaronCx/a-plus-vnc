import XCTest
@testable import PlusARD

/// Which strips lack nothing behind a loss (docs/protocol/ard.md 24.2 and 26.3,
/// item 14), strip by strip and with references that are made up.
final class StripLedgerTests: XCTestCase {
    /// A stream of strips by their counts, and a ledger that sees what comes.
    private struct Line {
        var ledger = StripLedger(limits: .standard)
        var countBits = 11
        var room = 15
        /// The decoding number of the strip with the count 0.
        var first: UInt16 = 65_000
        var followsLoss = false
        var sets: [[UInt8]]?

        /// Its head names the six strips before it too, as kept, or `keeps`. Behind a
        /// loss it is not given in any case. Returns whether it lacks nothing.
        @discardableResult
        mutating func strip(_ count: Int, uses: [Int] = [], keeps: [Int]? = nil, place: Int? = nil, isKey: Bool = false,
                            unit: [UInt8]? = nil, isLost: Bool = false) -> Bool {
            guard !isLost else {
                followsLoss = true
                return false
            }
            if isKey { followsLoss = false }
            let keeps = keeps ?? ((count - 6)..<count).filter { $0 >= 0 && !uses.contains($0) }
            let unit = unit ?? HeadWriter.strip(count: count, uses: uses.map { $0 - count }, keeps: keeps.map { $0 - count },
                                                countBits: countBits, isKey: isKey)
            let sets = isKey ? sets ?? HeadWriter.sets(countBits: countBits, room: room) : sets ?? []
            self.sets = nil
            let number = first &+ UInt16(truncatingIfNeeded: count)
            return ledger.take(VideoStrip(
                place: place ?? count % 4, source: 1, timeStamp: UInt32(count / 4),
                units: (sets + [unit]).map { VideoUnit(bytes: $0, number: number) }, isKey: isKey, followsLoss: followsLoss,
                firstArrival: 0, lastArrival: 0
            ), isGiven: !followsLoss)
        }
    }

    /// The film's strips through a ledger, but for these: which of them lack
    /// nothing.
    private func whole(_ film: Film, without lost: Set<Int>, countBits: Int = 11) -> Set<Int> {
        var ledger = StripLedger(limits: .standard)
        var (whole, followsLoss) = (Set<Int>(), false)
        for (index, units) in film.strips.enumerated() where !units.isEmpty {
            guard !lost.contains(index) else {
                followsLoss = true
                continue
            }
            let isKey = film.groups.contains { $0.lowerBound * 4 == index }
            if isKey { followsLoss = false }
            let number = UInt16(truncatingIfNeeded: 60_000 + film.weave!.strips[index]!.count)
            let strip = VideoStrip(place: index % 4, source: 1, timeStamp: 1, units: units.map { VideoUnit(bytes: $0, number: number) },
                                   isKey: isKey, followsLoss: followsLoss, firstArrival: 0, lastArrival: 0)
            if ledger.take(strip, isGiven: !followsLoss) { whole.insert(index) }
            XCTAssertLessThanOrEqual(ledger.counts.count, 16)
        }
        return whole
    }

    func testWithoutALossEveryStripLacksNothing() {
        for room in [4, 15] {
            let film = Film.woven(pictures: 700, groups: 2, room: room)
            XCTAssertEqual(whole(film, without: []), Set(film.strips.indices))
        }
    }

    /// One strip of each place, in a picture behind the third: what comes of it is
    /// what the film says, and the other places go on when it was not the first
    /// one.
    func testALossInEachPlace() {
        for room in [4, 15] {
            let film = Film.woven(pictures: 30, groups: 2, room: room)
            for lost in 0..<(4 * 30) {
                let whole = whole(film, without: [lost])
                XCTAssertEqual(whole, film.weave!.whole(without: [lost]), "\(lost)")
                let (picture, place) = (lost / 4, lost % 4)
                guard picture > 0, picture < 24 else { continue }
                // Whole again without a key picture: only the lower half, behind the
                // next strip that is made from the first place.
                for other in 0..<4 {
                    let strips = ((picture + 1)..<30).map { 4 * $0 + other }
                    let count = strips.count(where: whole.contains)
                    switch (place, other) {
                    case (0, 0): XCTAssertEqual(count, 0)
                    case (0, 1), (1, 0), (1, 2), (1, 3), (2, 0), (2, 1), (2, 3), (3, 0), (3, 1), (3, 2):
                        XCTAssertEqual(count, strips.count, "\(lost), \(other)")
                    case (1, 1): XCTAssertEqual(count, 0)
                    case (0, _): XCTAssertLessThan(count, 5)
                    default: XCTAssertGreaterThan(count, strips.count - 6)
                    }
                }
                XCTAssertTrue(whole.isSuperset(of: 120..<240), "the next group")
            }
        }
    }

    /// Two at a time, any two of eight pictures.
    func testTwoLosses() {
        let film = Film.woven(pictures: 20, groups: 1)
        for first in 0..<32 {
            for second in (first + 1)..<32 {
                XCTAssertEqual(whole(film, without: [first, second]), film.weave!.whole(without: [first, second]),
                               "\(first), \(second)")
            }
        }
    }

    /// And any number of them, with strips that the Mac left out in between: those
    /// have no decoding number, and nothing is made from them.
    func testManyLossesAndStripsThatWereLeftOut() {
        var random = SplitMix64Local(seed: 3)
        for round in 0..<40 {
            var left: Set<Int> = []
            for _ in 0..<(round % 4 * 20) { left.insert(Int(random.next() % 320)) }
            let film = Film.woven(pictures: 40, groups: 2, room: round % 2 == 0 ? 4 : 15) { left.contains(4 * $0 + $1) }
            var lost: Set<Int> = []
            for _ in 0..<(1 + random.next() % 9) { lost.insert(Int(random.next() % 320)) }
            // A key picture that is lost is another test's.
            lost.subtract([0, 160])
            XCTAssertEqual(whole(film, without: lost), film.weave!.whole(without: lost), "\(round)")
        }
    }

    /// The key strip is among what is lost. What is behind it counts from it: also
    /// where a count is one that a strip before it had, or goes on as if nothing
    /// had been.
    func testALostKeyPicture() {
        for before in [1, 2, 9, 40, 1_005, 2_046, 2_047, 2_048, 2_049] {
            for behind in [1, 2, 5, 1_003, 1_024, 2_046] {
                var line = Line()
                line.strip(0, isKey: true)
                for count in 1..<before { XCTAssertTrue(line.strip(count, uses: [count - 1]), "\(before)") }
                // The key strip has the number of `before`, and `behind` strips
                // behind it one comes again.
                line.strip(0, isLost: true)
                line.first = line.first &+ UInt16(before)
                for count in behind..<(behind + 6) {
                    XCTAssertFalse(line.strip(count, uses: [count - 1]), "\(before), \(behind), \(count)")
                }
                XCTAssertTrue(line.strip(0, isKey: true))
                XCTAssertTrue(line.strip(1, uses: [0]))
            }
        }
    }

    /// Nothing lacks nothing before the first key picture, whatever it says.
    func testInFrontOfTheFirstKeyPicture() {
        var line = Line()
        line.sets = HeadWriter.sets()
        line.followsLoss = true
        XCTAssertFalse(line.strip(1))
        XCTAssertFalse(line.strip(2, uses: [1]))
        XCTAssertFalse(line.strip(3, unit: HeadWriter.strip(count: 0, isKey: true)), "one from another place, behind a loss")
        XCTAssertTrue(line.strip(4, isKey: true))
        XCTAssertTrue(line.strip(5, uses: [4], unit: HeadWriter.strip(count: 1, uses: [-1])))
    }

    /// A head that cannot be read is one that is not there for those that are made
    /// from it, whether the decoder got it or not. The others are not concerned.
    func testAHeadThatCannotBeRead() {
        let garbage: [UInt8] = [0x02, 1, 0x80, 0, 0, 0, 0, 0x5a, 0x5a]
        var line = Line()
        line.strip(0, isKey: true)
        for count in 1..<8 { XCTAssertTrue(line.strip(count, uses: [max(0, count - 4)])) }
        // Without a loss it goes to the decoder, and what follows too.
        XCTAssertFalse(line.strip(8, unit: garbage))
        XCTAssertTrue(line.strip(9, uses: [5]))
        line.strip(10, isLost: true)
        XCTAssertTrue(line.strip(11, uses: [7]))
        XCTAssertFalse(line.strip(12, uses: [8]), "from the one that could not be read")
        XCTAssertTrue(line.strip(13, uses: [9]))
        XCTAssertFalse(line.strip(14, uses: [10]), "from the lost one")
        XCTAssertFalse(line.strip(15, unit: garbage))
        XCTAssertFalse(line.strip(16, uses: [11, 12]), "from a good one and another")
        XCTAssertTrue(line.strip(17, uses: [13], keeps: [10, 12]), "what is only kept may be missing")
        // A key picture whose head cannot be read, or its sets: nothing goes on
        // behind a loss until the next one.
        for damage in 0..<3 {
            var line = Line()
            line.sets = damage == 0 ? nil : HeadWriter.sets(room: damage == 1 ? 16 : 15).map { $0[0] == 0x44 && damage == 2 ? [0x44, 1] : $0 }
            XCTAssertFalse(line.strip(0, isKey: true, unit: damage == 0 ? [0x28, 1, 0x80, 0, 0, 0, 0, 0] : nil), "\(damage)")
            XCTAssertFalse(line.strip(1, uses: [0]))
            line.sets = HeadWriter.sets()
            line.first = line.first &+ 2
            XCTAssertTrue(line.strip(0, isKey: true))
            line.strip(1, isLost: true)
            XCTAssertTrue(line.strip(2, uses: [0]))
        }
    }

    /// The count's bits in a head begin anew: with 4 of them every fourth picture,
    /// and the decoding numbers once as well.
    func testACountThatWraps() {
        for countBits in [4, 5, 8, 11] {
            var line = Line(countBits: countBits, room: 7)
            line.first = UInt16(truncatingIfNeeded: 65_536 - 70)
            line.strip(0, isKey: true)
            var whole: Set<Int> = [0]
            for count in 1..<5_000 {
                let uses = [max(0, count - 4)]
                if count % 97 == 50 {
                    line.strip(count, isLost: true)
                    continue
                }
                let isWhole = uses.allSatisfy(whole.contains)
                XCTAssertEqual(line.strip(count, uses: uses), isWhole, "\(countBits) bits, \(count)")
                if isWhole { whole.insert(count) }
                if whole.isDisjoint(with: (count - 3)...count) { break }
            }
            XCTAssertGreaterThan(whole.max() ?? 0, 300)
        }
    }

    /// A decoder takes the higher bits of a count from the last strip it was given
    /// (H.265, 8.3.1). Behind half a round that it has not seen it would take the
    /// count for another one.
    func testMoreIsMissingThanHalfARound() {
        for (missing, isWhole) in [(1, true), (7, true), (8, false), (9, false), (30, false)] {
            var line = Line(countBits: 4)
            for count in 0...20 { line.strip(count, uses: count == 0 ? [] : [count - 1], isKey: count == 0) }
            for count in 21..<(21 + missing) { line.strip(count, isLost: true) }
            let next = 21 + missing
            XCTAssertEqual(line.strip(next, uses: missing < 15 ? [20] : []), isWhole, "\(missing)")
            // It stays so: what the decoder is not given does not help it.
            XCTAssertEqual(line.strip(next + 1, uses: [next]), isWhole, "\(missing)")
        }
        // Of strips that nothing is made from it takes nothing.
        var line = Line(countBits: 4)
        line.strip(0, isKey: true)
        for count in 1...8 {
            var unit = HeadWriter.strip(count: count, uses: [-count], countBits: 4)
            unit[0] = 0
            XCTAssertTrue(line.strip(count, unit: unit))
        }
        XCTAssertFalse(line.strip(9, uses: [0]))
    }

    /// A head that names pictures which are kept for long: by the lower bits of
    /// their count alone, or with the rounds it lies back.
    private func farHead(_ count: Int, _ countBits: Int = 4, far: [(bits: Int, rounds: Int?, isUsed: Bool)],
                         uses: [Int] = []) -> [UInt8] {
        var out = HeadWriter()
        out.flag(true); out.number(0); out.number(1); out.put(count & (1 << countBits - 1), countBits); out.flag(false)
        out.near(uses: uses.map { $0 - count }, isFirst: true)
        out.number(far.count)
        var last = 0
        for one in far {
            out.put(one.bits, countBits); out.flag(one.isUsed); out.flag(one.rounds != nil)
            if let rounds = one.rounds {
                out.number(rounds - last)
                last = rounds
            }
        }
        return out.unit(type: 1)
    }
    private func farSets(_ countBits: Int = 4) -> [[UInt8]] {
        [[0x40, 1, 0x5a], HeadWriter.sequence(countBits: countBits) { $0.number(0); $0.flag(true); $0.number(0) }, HeadWriter.picture()]
    }

    /// Pictures that are kept for long, named by their whole count.
    func testFarPictures() {
        var line = Line(countBits: 4)
        line.sets = farSets()
        line.strip(0, isKey: true)
        XCTAssertTrue(line.strip(1, unit: farHead(1, far: [], uses: [0])))
        // Strip 0 stays for a long time, and strip 1 is not named and so is gone.
        for count in 2..<40 {
            XCTAssertTrue(line.strip(count, unit: farHead(count, far: [(0, count / 16, true)], uses: [count - 1])), "\(count)")
        }
        XCTAssertEqual(line.ledger.counts, [0, 38, 39])
        line.strip(40, isLost: true)
        XCTAssertTrue(line.strip(41, unit: farHead(41, far: [(0, 2, true)], uses: [39])))
        XCTAssertTrue(line.strip(42, unit: farHead(42, far: [(8, 0, false), (0, 2, true)], uses: [41])), "40 is only kept")
        XCTAssertFalse(line.strip(43, unit: farHead(43, far: [(8, 0, true)], uses: [42])), "from the lost one")
        XCTAssertFalse(line.strip(44, unit: farHead(44, far: [(0, 2, true)], uses: [42])), "gone, for the head before did not name it")
    }

    /// The lower bits alone fit another picture as well, and a decoder that has only
    /// that one takes it and says nothing (H.265, 8.3.2). So such a head tells
    /// nothing, also where only one that is still there fits.
    func testFarPicturesByTheirLowerBits() {
        // A key picture is lost, a whole number of rounds behind the one before it:
        // neither the count nor the decoding number shows it. The strip behind it is
        // made from it alone.
        for countBits in [4, 11] {
            let round = 1 << countBits
            var line = Line(countBits: countBits)
            line.sets = farSets(countBits)
            line.strip(0, isKey: true)
            for count in 1..<round {
                XCTAssertTrue(line.strip(count, unit: farHead(count, countBits, far: [(0, 0, false)], uses: [count - 1])))
            }
            line.strip(round, isLost: true)
            var other = line
            XCTAssertFalse(line.strip(round + 1, unit: farHead(1, countBits, far: [(0, nil, true)])), "\(countBits) bits")
            XCTAssertFalse(line.strip(round + 2, unit: farHead(2, countBits, far: [], uses: [1])), "from that one")
            XCTAssertFalse(other.strip(round + 1, unit: farHead(1, countBits, far: [(0, 0, true)])), "by the whole count")
        }
        // Without a loss it goes to the decoder like any other, and what does not
        // build on it goes on behind the next one.
        var line = Line(countBits: 4)
        line.sets = farSets()
        line.strip(0, isKey: true)
        line.strip(1, unit: farHead(1, far: [], uses: [0]))
        XCTAssertFalse(line.strip(2, unit: farHead(2, far: [(0, nil, true)], uses: [1])))
        line.strip(3, isLost: true)
        XCTAssertTrue(line.strip(4, unit: farHead(4, far: [(0, 0, true)], uses: [1])))
        XCTAssertFalse(line.strip(5, unit: farHead(5, far: [], uses: [2])))
        XCTAssertFalse(line.strip(6, unit: farHead(6, far: [(0, nil, false)], uses: [4])), "also one that is only kept")
    }

    /// Other parameter sets in front of a strip that is no key picture. The
    /// decoder gets another description, and what it had is gone; or it does not
    /// see them, if it does not get the strip.
    func testAnotherDescription() {
        var line = Line()
        line.strip(0, isKey: true)
        line.sets = HeadWriter.sets()
        XCTAssertTrue(line.strip(1, uses: [0]), "the same again are none")
        line.sets = HeadWriter.sets(room: 9)
        XCTAssertFalse(line.strip(2, uses: [1]))
        XCTAssertFalse(line.strip(3, uses: [2]))
        XCTAssertTrue(line.strip(4, isKey: true, unit: HeadWriter.strip(count: 0, isKey: true)))

        line = Line()
        line.strip(0, isKey: true)
        line.strip(1, isLost: true)
        XCTAssertTrue(line.strip(2, uses: [0]))
        line.sets = HeadWriter.sets(countBits: 9)
        XCTAssertFalse(line.strip(3, uses: [0]), "not given, so the decoder has the old ones")
        XCTAssertFalse(line.strip(4, uses: [2]))
    }

    /// The numbers go back, or stand still.
    func testNumbersThatDoNotGoOn() {
        for number in [5, 3] {
            var line = Line()
            line.strip(0, isKey: true)
            for count in 1...5 { line.strip(count, uses: [count - 1]) }
            XCTAssertFalse(line.strip(number, uses: [number - 1]))
            XCTAssertFalse(line.strip(6, uses: [5]))
            XCTAssertEqual(line.ledger.counts, [])
        }
    }

    /// The decoder has lost all it had: nothing until the next key picture. And the
    /// places whose newest strip it did not get.
    func testForgettingAndHoldingBack() {
        var line = Line()
        line.strip(0, isKey: true)
        for count in 1..<8 { line.strip(count, uses: [max(0, count - 4)]) }
        line.strip(8, isLost: true)
        XCTAssertTrue(line.strip(9, uses: [5]))
        XCTAssertFalse(line.strip(12, uses: [8]))
        XCTAssertEqual(line.ledger.heldBack, [0])
        line.ledger.forget()
        XCTAssertFalse(line.strip(13, uses: [9]))
        XCTAssertEqual(line.ledger.heldBack, [0, 1])
        XCTAssertFalse(line.strip(14, unit: HeadWriter.strip(count: 0, isKey: true)),
                       "a key strip that is not the first one does not begin anything")
        XCTAssertFalse(line.strip(15, uses: [14], unit: HeadWriter.strip(count: 1, uses: [-1])))
        XCTAssertEqual(line.ledger.heldBack, [0, 1, 2, 3])
        XCTAssertTrue(line.strip(16, isKey: true, unit: HeadWriter.strip(count: 0, isKey: true)))
        XCTAssertEqual(line.ledger.heldBack, [1, 2, 3])
        // Behind a loss one from another place needs nothing either.
        line.strip(17, isLost: true)
        XCTAssertTrue(line.strip(18, unit: HeadWriter.strip(count: 0, isKey: true)))
        XCTAssertEqual(line.ledger.heldBack, [1, 3])
    }
}
