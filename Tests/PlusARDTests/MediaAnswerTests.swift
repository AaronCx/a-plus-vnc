import Foundation
import XCTest
@testable import PlusARD

/// What a Mac says with encoding 1010 (docs/protocol/ard.md 20.1, 20.7): the
/// ports it names, then its answer to an offer. Every byte here is made up;
/// the property lists are written by the system from made-up content.
final class MediaAnswerTests: XCTestCase {
    private static let blob = "avcMediaStreamNegotiatorMediaBlob"
    private static let endpoint = "avcMediaStreamOptionRemoteEndpointInfo"
    private static let sound = [blob: Data(repeating: 0x51, count: 142),
                                               endpoint: Data(repeating: 0x52, count: 37)]
    private static let picture = [blob: Data(repeating: 0x61, count: 289),
                                                 endpoint: Data(repeating: 0x62, count: 37)]

    static func binary(_ list: Any) throws -> [UInt8] {
        [UInt8](try PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0))
    }

    private static func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }

    /// An answer: the length field, the front and the blocks.
    static func answer(_ sound: [UInt8], _ picture: [UInt8], second: [UInt8] = [],
                       version: [UInt8] = [0, 2, 0, 2]) -> [UInt8] {
        let front = version + [0, 0, 0, 1] + u16(sound.count) + u16(picture.count) + u16(second.count) + [0, 0, 0, 0]
        let body = front + sound + picture + second
        return u16(body.count) + body
    }

    private func read(_ bytes: [UInt8], _ limits: ARDLimits = .standard) -> MediaAnnouncement {
        bytes.withUnsafeBytes { MediaAnnouncement.read($0, limits: limits) }
    }

    private func isUnreadable(_ bytes: [UInt8], _ limits: ARDLimits = .standard) -> Bool {
        if case .unreadable = read(bytes, limits) { return true }
        return false
    }

    private struct Unread: Error {}

    private func answered(_ bytes: [UInt8]) throws -> MediaAnswer {
        guard case .answer(let answer) = read(bytes) else {
            throw Unread()
        }
        return answer
    }

    // MARK: The refusal

    /// 20.7 and 33.15: the Mac's no is known by its first two numbers, 3 and 1.
    func testARefusalIsKnownByItsTwoNumbers() {
        XCTAssertEqual(MediaPlay.data(.refusal).count, 20)
        for bytes in [MediaPlay.data(.refusal), [0, 4, 0, 3, 0, 1], [0, 6, 0, 3, 0, 1, 9, 9]] as [[UInt8]] {
            XCTAssertEqual(read(bytes), .refusal, "\(bytes.count)")
            XCTAssertEqual("\(read(bytes))", "refused")
        }
        for bytes in [[0, 4, 0, 3, 0, 0], [0, 4, 0, 3, 0, 2], [0, 4, 0, 1, 0, 3], [0, 5, 0, 3, 0, 1], [0, 2, 0, 3],
                      [0, 0]] as [[UInt8]] {
            XCTAssertTrue(isUnreadable(bytes), "\(bytes)")
        }
    }

    // MARK: The first announcement

    private static let ports = hex("0024 0001 0001 00000000 17d4 00000001 17d5 00000001") + [UInt8](repeating: 0, count: 16)

    func testTheAnnouncementNamesTwoPorts() {
        XCTAssertEqual(Self.ports.count, 38)
        XCTAssertEqual(read(Self.ports), .ports(sound: 6_100, picture: 6_101))
    }

    func testAPortBelowRow55IsNone() {
        var bytes = Self.ports
        bytes.replaceSubrange(10..<12, with: [0x03, 0xff])
        XCTAssertEqual(read(bytes), .ports(sound: nil, picture: 6_101))
        bytes.replaceSubrange(16..<18, with: [0, 0])
        XCTAssertEqual(read(bytes), .ports(sound: nil, picture: nil))
    }

    /// The two edges: 1,024 is the lowest port of row 55, and 18 bytes are
    /// the fewest that hold both ports.
    func testTheLowestPortAndTheShortestAnnouncement() {
        func shortest(_ sound: [UInt8], _ picture: [UInt8]) -> [UInt8] {
            hex("0010 0001 0001 00000000") + sound + hex("00000001") + picture
        }
        XCTAssertEqual(read(shortest([0x04, 0x00], [0x03, 0xff])), .ports(sound: 1_024, picture: nil))
        XCTAssertEqual(read(shortest([0x03, 0xff], [0x04, 0x00])), .ports(sound: nil, picture: 1_024))
        // One byte less, with a length field that says so.
        var short = shortest([0x17, 0xd4], [0x17, 0xd5])
        XCTAssertEqual(short.count, 18)
        short.removeLast()
        short[1] = 15
        XCTAssertEqual(read(short), .unreadable(version: 0x0001_0001))
    }

    func testAnAnnouncementOfAnotherLengthOrVersionSaysNothing() {
        XCTAssertEqual(read([]), .unreadable(version: nil))
        XCTAssertEqual(read([0]), .unreadable(version: nil))
        XCTAssertEqual(read([0, 0]), .unreadable(version: nil))
        XCTAssertEqual(read([0, 4, 0, 1, 0, 1]), .unreadable(version: 0x0001_0001))
        // The length field and the bytes that are there disagree.
        XCTAssertTrue(isUnreadable(Self.ports + [0]))
        XCTAssertTrue(isUnreadable(Array(Self.ports.dropLast())))
        var other = Self.ports
        other[5] = 2
        XCTAssertEqual(read(other), .unreadable(version: 0x0001_0002))
    }

    // MARK: The answer

    func testTheAnswerHoldsAListForSoundAndOneForThePicture() throws {
        let answer = try answered(Self.answer(try Self.binary(Self.sound), try Self.binary(Self.picture)))
        XCTAssertEqual(answer.options, 1)
        XCTAssertEqual(answer.sound?.mediaBlob, [UInt8](repeating: 0x51, count: 142))
        XCTAssertEqual(answer.sound?.endpointInfo, [UInt8](repeating: 0x52, count: 37))
        XCTAssertEqual(answer.picture?.mediaBlob, [UInt8](repeating: 0x61, count: 289))
        XCTAssertEqual(answer.picture?.endpointInfo, [UInt8](repeating: 0x62, count: 37))
    }

    func testAStreamWithoutABlockIsNoneAndASecondPictureIsPassedOver() throws {
        let picture = try Self.binary(Self.picture)
        let mute = try answered(Self.answer([], picture))
        XCTAssertNil(mute.sound)
        XCTAssertNotNil(mute.picture)
        let blind = try answered(Self.answer(picture, []))
        XCTAssertNil(blind.picture)
        XCTAssertNotNil(try answered(Self.answer(picture, picture, second: [9, 9, 9])).picture)
    }

    func testBlocksThatDoNotAddUpToTheLengthSayNothing() throws {
        let good = Self.answer(try Self.binary(Self.sound), try Self.binary(Self.picture))
        XCTAssertFalse(isUnreadable(good))
        // The low byte of the length, of A, of P and of Q.
        for at in [1, 11, 13, 15] {
            for step in [1, 255] {
                var bytes = good
                bytes[at] = bytes[at] &+ UInt8(step)
                XCTAssertTrue(isUnreadable(bytes), "byte \(at), \(step)")
            }
        }
        // The high byte: far beyond the end.
        for at in [0, 10, 12, 14] {
            var bytes = good
            bytes[at] = 0xff
            XCTAssertTrue(isUnreadable(bytes), "byte \(at)")
        }
        // Bytes behind the blocks, which the length counts.
        var more = good + [0]
        more.replaceSubrange(0..<2, with: Self.u16(more.count - 2))
        XCTAssertTrue(isUnreadable(more))
        // One list's bytes given to the other: the sum is right.
        var moved = good
        moved[11] += 1
        moved[13] -= 1
        XCTAssertTrue(isUnreadable(moved))
        for count in good.indices { XCTAssertTrue(isUnreadable(Array(good[..<count])), "cut at \(count)") }
    }

    func testAnswersOfAnotherVersionAndAListAboveItsBoundSayNothing() throws {
        let sound = try Self.binary(Self.sound)
        let picture = try Self.binary(Self.picture)
        XCTAssertEqual(read(Self.answer(sound, picture, version: [0, 2, 0, 3])), .unreadable(version: 0x0002_0003))
        var limits = ARDLimits.standard
        limits.mediaAnswerListBytes = picture.count
        XCTAssertFalse(isUnreadable(Self.answer(sound, picture), limits))
        limits.mediaAnswerListBytes = picture.count - 1
        XCTAssertTrue(isUnreadable(Self.answer(sound, picture), limits))
    }

    func testAListWithoutBothItemsSaysNothingAndOneWithMoreIsRead() throws {
        let good = try Self.binary(Self.picture)
        let bad: [[String: Any]] = [
            [Self.blob: Data([1])], [Self.endpoint: Data([1])], [:],
            [Self.blob: "text", Self.endpoint: Data([1])], [Self.blob: Data([1]), Self.endpoint: 7],
            [Self.blob: [Data([1])], Self.endpoint: Data([1])],
        ]
        for list in bad {
            XCTAssertTrue(isUnreadable(Self.answer(try Self.binary(list), good)), "\(list.keys)")
            XCTAssertTrue(isUnreadable(Self.answer(good, try Self.binary(list))), "\(list.keys)")
        }
        var more: [String: Any] = Self.sound
        more["avcMediaStreamNegotiatorMode"] = 7
        more["Übertragung"] = ["a": [1, 2]]
        more["when"] = Date(timeIntervalSince1970: 0)
        let answer = try answered(Self.answer(try Self.binary(more), good))
        XCTAssertEqual(answer.sound?.mediaBlob.count, 142)
    }

    // MARK: The packed part alone

    /// What a Mac sends for a stream when the offer had no entry about the
    /// remote end: bytes that begin as a new zlib stream does.
    static func bare(_ count: Int) -> [UInt8] { [0x78, 0xda] + [UInt8](repeating: 0x53, count: count - 2) }

    func testABlockCanBeThePackedPartAlone() throws {
        let answer = try answered(Self.answer(Self.bare(145), Self.bare(187)))
        XCTAssertEqual(answer.sound, MediaAnswer.Stream(mediaBlob: Self.bare(145), endpointInfo: nil))
        XCTAssertEqual(answer.picture, MediaAnswer.Stream(mediaBlob: Self.bare(187), endpointInfo: nil))
        XCTAssertEqual("\(answer)", "answer, options 1, sound 145 bytes, picture 187 bytes")
        // Each block says for itself what it is.
        let list = try Self.binary(Self.sound)
        let mixed = try answered(Self.answer(list, Self.bare(289)))
        XCTAssertEqual(mixed.sound?.endpointInfo?.count, 37)
        XCTAssertNil(mixed.picture?.endpointInfo)
        XCTAssertEqual("\(mixed)", "answer, options 1, sound 142 and 37 bytes, picture 289 bytes")
        XCTAssertNil(try answered(Self.answer([], Self.bare(187))).sound)
        XCTAssertNil(try answered(Self.answer(Self.bare(145), [])).picture)
    }

    /// Our own proposals' packed parts are such streams too, at whatever
    /// level they were packed; what is inside is not looked at.
    func testAnyBeginningThatZlibTakesIsAPackedPart() throws {
        let other = Self.bare(200)
        for second in [0x01, 0x5e, 0x9c, 0xda] as [UInt8] {
            XCTAssertFalse(isUnreadable(Self.answer([0x78, second, 1], other)), "78 \(second)")
        }
        let own = try ReadProposal(try XCTUnwrap(MediaProposals.own()).sound).packed
        XCTAssertEqual(try answered(Self.answer(own, other)).sound?.mediaBlob, own)
        // The two bytes alone are a beginning with nothing behind it.
        XCTAssertFalse(isUnreadable(Self.answer([0x78, 0xda], other)))
    }

    func testABlockThatIsNeitherSaysNothing() throws {
        let good = Self.bare(187)
        let list = try Self.binary(Self.sound)
        let bad: [(String, [UInt8])] = [
            ("one byte", [0x78]), ("text", Array("AUDIO".utf8)), ("zeros", [UInt8](repeating: 0, count: 145)),
            ("a message that is not packed", hex("08 01 10 01 1a 10")), ("a check that does not hold", [0x78, 0xdb, 1]),
            ("the two bytes the other way round", [0xda, 0x78, 1]), ("gzip", hex("1f 8b 08 00 00 00")),
            ("a list without its first byte", Array(list.dropFirst())), ("part of the list's word", Array(list[..<7])),
            ("the list's word in another version", Array("bplist01".utf8) + list[8...]),
            ("a list that is cut off", Array(list.dropLast())), ("a packed part that begins late", [0] + good),
        ]
        for (what, block) in bad {
            XCTAssertTrue(isUnreadable(Self.answer(block, good)), "\(what), for the sound")
            XCTAssertTrue(isUnreadable(Self.answer(good, block)), "\(what), for the picture")
        }
        let answer = Self.answer(Self.bare(145), good)
        for count in answer.indices { XCTAssertTrue(isUnreadable(Array(answer[..<count])), "cut at \(count)") }
        // One block's byte given to the other: the second begins wrongly.
        for step in [1, 255] as [UInt8] {
            var moved = answer
            moved[11] &+= step
            moved[13] &-= step
            XCTAssertTrue(isUnreadable(moved), "moved by \(step)")
        }
    }

    func testAPackedPartIsBoundLikeAList() {
        var limits = ARDLimits.standard
        XCTAssertEqual(limits.mediaAnswerListBytes, 16 * 1_024)
        limits.mediaAnswerListBytes = 187
        XCTAssertFalse(isUnreadable(Self.answer(Self.bare(145), Self.bare(187)), limits))
        XCTAssertTrue(isUnreadable(Self.answer(Self.bare(145), Self.bare(188)), limits))
        XCTAssertTrue(isUnreadable(Self.answer(Self.bare(188), Self.bare(145)), limits))
        let most = ARDLimits.standard.mediaAnswerListBytes
        XCTAssertFalse(isUnreadable(Self.answer(Self.bare(most), Self.bare(most))))
        XCTAssertTrue(isUnreadable(Self.answer(Self.bare(most + 1), Self.bare(most))))
    }

    // MARK: The list

    func testOnlyABinaryListIsRead() throws {
        let good = try Self.binary(Self.picture)
        for format in [PropertyListSerialization.PropertyListFormat.xml] {
            let text = [UInt8](try PropertyListSerialization.data(fromPropertyList: Self.sound, format: format, options: 0))
            XCTAssertTrue(isUnreadable(Self.answer(text, good)))
        }
        XCTAssertTrue(isUnreadable(Self.answer(Array("bplist00".utf8), good)))
        XCTAssertTrue(isUnreadable(Self.answer(try Self.binary([Data([1])]), good)))
    }

    /// Whatever prints an answer shows sizes and none of the bytes: the Mac's
    /// lists can hold names and addresses.
    func testNothingThatPrintsAnAnswerShowsWhatIsInIt() throws {
        let secret: [String: Any] = [Self.blob: Data("mac-name".utf8), Self.endpoint: Data("mac-place".utf8)]
        let list = try Self.binary(secret)
        let said = read(Self.answer(list, list))
        var texts = ["\(said)", String(reflecting: said), "\([said])"]
        var dumped = ""
        dump(said, to: &dumped)
        if case .answer(let answer) = said {
            texts.append("\(answer) \(String(reflecting: answer)) \(answer.sound as Any)")
            dump(answer, to: &dumped)
            dump(answer.sound, to: &dumped)
        } else {
            XCTFail("no answer read")
        }
        // The other form.
        let bare = read(Self.answer([0x78, 0xda] + Array("mac-name".utf8), [0x78, 0xda] + Array("mac-place".utf8)))
        XCTAssertEqual("\(bare)", "answer, options 1, sound 10 bytes, picture 11 bytes")
        texts += ["\(bare)", String(reflecting: bare)]
        dump(bare, to: &dumped)
        texts.append(dumped)
        for text in texts {
            XCTAssertFalse(text.contains("mac-"), text)
            // "mac-" as numbers, on one line or one a line.
            XCTAssertFalse(text.contains("109, 97, 99") || text.contains("- 109\n"), text)
        }
        XCTAssertEqual("\(said)", "answer, options 1, sound 8 and 9 bytes, picture 8 and 9 bytes")
        XCTAssertEqual("\(read(Self.ports))", "ports 6100 and 6101")
    }

    // MARK: The property list's own numbers

    private func flat(_ bytes: [UInt8], _ names: [String] = ["a"], _ limits: ARDLimits = .standard) -> [String: [UInt8]]? {
        bytes.withUnsafeBytes { FlatPropertyList.data(named: names, in: $0, limits: limits) }
    }

    func testDataOfEveryLengthTheListCanWriteIsReadAsTheSystemWroteIt() throws {
        for count in [0, 1, 14, 15, 16, 255, 256, 300, 5_000] {
            let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            for name in ["a", "fourteen chars", "fifteen charact", String(repeating: "long name ", count: 30)] {
                let read = try XCTUnwrap(flat(try Self.binary([name: data, "other": 5]), [name]), "\(count), \(name)")
                XCTAssertEqual(read[name], [UInt8](data))
            }
        }
        // Enough entries for a count of its own and offsets of two bytes.
        var many: [String: Data] = [:]
        for index in 0..<60 { many["name \(index)"] = Data([UInt8(index), 1, 2, 3]) }
        XCTAssertEqual(flat(try Self.binary(many), ["name 59"])?["name 59"], [59, 1, 2, 3])
        var limits = ARDLimits.standard
        limits.mediaAnswerListEntries = 59
        XCTAssertNil(flat(try Self.binary(many), ["name 59"], limits))
    }

    /// The list `{"a": <01 02 03>}`, 52 bytes: the word at its front, a
    /// dictionary with one name and one value, both, their three places, and
    /// the end with its numbers.
    private static let small = Array("bplist00".utf8) + hex("d1 01 02") + hex("51 61") + hex("43 01 02 03")
        + hex("08 0b 0d") + hex("000000000000 01 01 0000000000000003 0000000000000000 0000000000000011")

    func testEveryNumberOfAListIsHostile() throws {
        XCTAssertEqual(try Self.binary(["a": Data([1, 2, 3])]), Self.small)
        XCTAssertEqual(flat(Self.small), ["a": [1, 2, 3]])
        let end = Self.small.count - 32
        let most = [UInt8](repeating: 0xff, count: 8)
        var bad: [(String, [UInt8])] = []
        func change(_ what: String, _ at: Int, _ bytes: [UInt8]) {
            var list = Self.small
            list.replaceSubrange(at..<(at + bytes.count), with: bytes)
            bad.append((what, list))
        }
        for width in [0, 9, 255] {
            change("width of a place \(width)", end + 6, [UInt8(width)])
            change("width of a reference \(width)", end + 7, [UInt8(width)])
        }
        change("no objects", end + 8, [UInt8](repeating: 0, count: 8))
        change("the most objects", end + 8, most)
        change("a multiple that runs over", end + 8, [0x20, 0, 0, 0, 0, 0, 0, 1])
        change("the first object beyond the last", end + 16, [0, 0, 0, 0, 0, 0, 0, 3])
        change("the first object at the most", end + 16, most)
        change("the first object no dictionary", end + 16, [0, 0, 0, 0, 0, 0, 0, 2])
        change("the places at the most", end + 24, most)
        change("the places in the end", end + 24, [0, 0, 0, 0, 0, 0, 0, 0x12])
        change("the places in the front", end + 24, [0, 0, 0, 0, 0, 0, 0, 1])
        change("a name beyond the objects", 9, [3])
        change("a value beyond the objects", 10, [3])
        change("the dictionary holds itself", 10, [0])
        change("more entries than bytes", 8, [0xde])
        change("a count with no number behind it", 8, [0xdf])
        change("a set", 8, [0xc1])
        change("data longer than the list", 13, [0x4e])
        change("data with a count that is no number", 13, [0x4f, 0x51])
        change("data with a count of eight bytes", 13, [0x4f, 0x13])
        change("a place in the end", 19, [0x14])
        change("a place at the most", 19, [0xff])
        for (what, list) in bad { XCTAssertNil(flat(list), what) }
        for count in Self.small.indices { XCTAssertNil(flat(Array(Self.small[..<count])), "cut at \(count)") }
    }

    /// `value` in `width` bytes, the high ones first, also in more than 8.
    private static func number(_ value: Int, _ width: Int) -> [UInt8] {
        (0..<width).reversed().map { $0 < 8 ? UInt8(truncatingIfNeeded: value >> (8 * $0)) : 0 }
    }

    /// A list of these objects, the first of them on top.
    private static func list(_ objects: [[UInt8]], placeWidth: Int = 1, referenceWidth: Int = 1) -> [UInt8] {
        var list = Array("bplist00".utf8)
        var places: [UInt8] = []
        for object in objects {
            places += number(list.count, placeWidth)
            list += object
        }
        let table = list.count
        return list + places + hex("000000000000") + [UInt8(placeWidth), UInt8(referenceWidth)]
            + number(objects.count, 8) + number(0, 8) + number(table, 8)
    }

    /// One thing is wrong in each list that is refused here, and everything
    /// else fits it: a reader without the check for that one thing would read
    /// `{"a": <01 02 03>}` out of it.
    func testEachCheckOfAListAlone() {
        let name = hex("51 61"), data = hex("43 01 02 03")
        let small = [hex("d1 01 02"), name, data]
        XCTAssertEqual(Self.list(small), Self.small)
        // The word at the front.
        for at in 0..<8 {
            var list = Self.small
            list[at] ^= 1
            XCTAssertNil(flat(list), "byte \(at) of the word")
        }
        // The two widths.
        for width in 1...12 {
            let expected: [String: [UInt8]]? = width <= 8 ? ["a": [1, 2, 3]] : nil
            XCTAssertEqual(flat(Self.list(small, placeWidth: width)), expected, "a place of \(width) bytes")
            let wide = [[0xd1] + Self.number(1, width) + Self.number(2, width), name, data]
            XCTAssertEqual(flat(Self.list(wide, referenceWidth: width)), expected, "a reference of \(width) bytes")
        }
        // The number that is an object's count: its kind, then its width.
        func counted(_ first: UInt8, _ width: Int) -> [UInt8] {
            Self.list([small[0], name, [0x4f, first] + Self.number(3, width) + [1, 2, 3]])
        }
        for kind in 0..<16 as Range<UInt8> {
            XCTAssertEqual(flat(counted(kind << 4, 1)), kind == 1 ? ["a": [1, 2, 3]] : nil, "a count of kind \(kind)")
        }
        for power in 0..<14 as Range<UInt8> {
            XCTAssertEqual(flat(counted(0x10 | power, 1 << Int(power))), power <= 3 ? ["a": [1, 2, 3]] : nil,
                           "a count of \(1 << Int(power)) bytes")
        }
        // The table inside the word at the front. This one would be refused
        // without its check too: no byte of the word begins a dictionary.
        for table in 0..<8 as Range<UInt8> {
            var list = Self.small
            list[list.count - 1] = table
            XCTAssertNil(flat(list), "the table at \(table)")
        }
    }

    /// `{"a": <07>, "b": {tower, tower}}`: a set of two equal towers of
    /// arrays, each floor holding the next one twice.
    private static func towers(_ floors: Int) -> [UInt8] {
        var objects: [[UInt8]] = [hex("d2 0001 0002 0003 0004"), hex("51 61"), hex("51 62"), hex("41 07"),
                                  hex("c2 0005") + u16(5 + floors)]
        for tower in 0..<2 {
            for floor in 0..<floors {
                let next = u16(floor == floors - 1 ? 3 : 5 + tower * floors + floor + 1)
                objects.append([0xa2] + next + next)
            }
        }
        return list(objects, placeWidth: 2, referenceWidth: 2)
    }

    /// Why no list of a Mac is opened by the system's reader: the set makes
    /// `PropertyListSerialization` compare the towers floor by floor, which
    /// took it 1 second with 26 floors, 4 to 5 with 28 and 16 to 20 with 30,
    /// in 490 bytes (macOS 27.2 on an M4). Ours reads one flat dictionary and
    /// looks at nothing else. The time is this thread's own, so that other
    /// work on the machine does not count.
    func testATowerOfArraysCostsNothing() throws {
        // The system reads such a list, so nothing but the towers is hard
        // about it.
        let low = try PropertyListSerialization.propertyList(from: Data(Self.towers(4)), format: nil)
        XCTAssertEqual((low as? [String: Any])?.keys.sorted(), ["a", "b"])
        let high = Self.towers(30)
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let value = flat(high)
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        XCTAssertEqual(value, ["a": [7]])
        XCTAssertLessThan(seconds, 1)
        XCTAssertNil(flat(Self.towers(4), ["a", "b"]))
    }
}
