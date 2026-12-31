import Foundation
import Synchronization
@testable import PlusARD
@testable import PlusRFB

/// The video a made-up Mac has to show: strips of one or more groups of
/// pictures, each group beginning with a key picture.
struct Film: Sendable {
    /// Every strip, four to a picture, with the parameter sets in front of
    /// all four strips of a key picture (docs/protocol/ard.md 24.1).
    let strips: [[[UInt8]]]
    /// The pictures of each group.
    let groups: [Range<Int>]
    /// Which strips each one is made from, if their heads say so. Nil: each from
    /// the one before it, and the heads cannot be read or say the same.
    var weave: Weave?

    init(_ encoded: EncodedStrips, picturesInGroup: Int) {
        let pictures = encoded.strips.count / 4
        strips = encoded.strips.indices.map(encoded.units)
        groups = stride(from: 0, to: pictures, by: picturesInGroup).map {
            $0..<min(pictures, $0 + picturesInGroup)
        }
    }

    /// Units that hold no video, for tests without a decoder: a strip of a key
    /// picture has `keyBytes`, any other `bytes`. Its place in the film stands
    /// in it. With real `sets` a scripted decoder takes them.
    static func made(pictures: Int = 600, groups: Int = 4, bytes: Int = 90, keyBytes: Int = 400,
                     sets: [[UInt8]]? = nil) -> Film {
        let sets = sets ?? [32, 33, 34].map { [$0 << 1, 1] + [UInt8](repeating: $0, count: 18) }
        let strips = (0..<(4 * pictures * groups)).map { index -> [[UInt8]] in
            let isKeyStrip = index % (4 * pictures) == 0
            let isKeyPicture = index % (4 * pictures) < 4
            let mark = withUnsafeBytes(of: UInt32(index).bigEndian) { Array($0) }
            return [[isKeyStrip ? 0x28 : 0x02, 1, 0x80] + mark
                + [UInt8](repeating: 0x5a, count: (isKeyPicture ? keyBytes : bytes) - 7)]
        }
        return Film(EncodedStrips(width: 128, height: 32, sets: sets, strips: strips), picturesInGroup: pictures)
    }

    static let long = made()

    /// The same with heads that can be read, made as a Mac makes them. Its place in
    /// the film stands at the end of each strip (`mark`). `sets`: those of an
    /// encoder in place of ours. A strip that is left out is empty.
    static func woven(pictures: Int = 600, groups: Int = 4, bytes: Int = 90, keyBytes: Int = 400,
                      countBits: Int = 11, room: Int = 15, sets: [[UInt8]]? = nil,
                      turns: (Int, Int) -> Bool = Weave.turns, leavesOut: (Int, Int) -> Bool = { _, _ in false }) -> Film {
        let weave = Weave(pictures: pictures * groups, group: pictures, room: room, turns: turns, leavesOut: leavesOut)
        let strips = weave.strips.enumerated().map { index, strip -> [[UInt8]] in
            guard let strip else { return [] }
            let filler = [UInt8](repeating: 0x5a, count: (index % (4 * pictures) < 4 ? keyBytes : bytes) - 40)
            return [HeadWriter.strip(count: strip.count, uses: weave.away(strip.uses, from: index),
                                     keeps: weave.away(strip.keeps, from: index), countBits: countBits,
                                     isKey: index % (4 * pictures) == 0, hasSets: sets != nil, then: filler + mark(index))]
        }
        var film = Film(EncodedStrips(width: 128, height: 32, sets: sets ?? HeadWriter.sets(countBits: countBits, room: room),
                                      strips: strips), picturesInGroup: pictures)
        film.weave = weave
        return film
    }

    /// Four bytes that no start of a unit can be in, and back.
    static func mark(_ index: Int) -> [UInt8] { [18, 12, 6, 0].map { 0x40 | UInt8(index >> $0 & 63) } }
    static func index(_ mark: some Sequence<UInt8>) -> Int { mark.reduce(0) { $0 << 6 | Int($1 & 63) } }

    /// Every strip is one unit that begins with this byte: a form of video that
    /// is none we know.
    static func unknown(_ first: UInt8) -> Film {
        let strips = (0..<2_400).map { _ in [[first, 1] + [UInt8](repeating: 0xff, count: 88)] }
        return Film(EncodedStrips(width: 128, height: 32, sets: [], strips: strips), picturesInGroup: 600)
    }
}

/// The sending side of a Mac's media, made from the facts of
/// docs/protocol/ard.md 21 to 27 and from none of the client's code: it cuts
/// strips into packets, numbers and protects them, sends sixty pictures a
/// second, its reports and its sound, and answers requests for a key picture.
/// It opens what the client sends in a second way as well, and writes down
/// whatever is wrong with it.
///
/// It has no clock and no socket. `FakeMediaMac` gives it both, and
/// `MediaRun` neither.
struct MediaMac {
    /// 46 bytes each (22.1). Up is from the client to the Mac.
    struct Keys: Sendable {
        var up: PerChannel<[UInt8]>
        var down: PerChannel<[UInt8]>

        init(seed: UInt64) {
            var random = SplitMix64Local(seed: seed)
            func key() -> [UInt8] { (0..<46).map { _ in UInt8(truncatingIfNeeded: random.next()) } }
            up = PerChannel { _ in key() }
            down = PerChannel { _ in key() }
        }

        /// Those of a media offer (20.3): each stream's two keys stand in
        /// front of its proposal. Nil when the lengths do not add up.
        init?(offer: [UInt8]) {
            func number(_ at: Int) -> Int { Int(offer[at]) << 8 | Int(offer[at + 1]) }
            guard offer.count >= 220, offer[0] == 28, number(2) == offer.count - 4 else { return nil }
            let (sound, picture) = (number(10), number(12))
            guard offer.count == 36 + 4 * 46 + sound + picture else { return nil }
            func key(_ at: Int) -> [UInt8] { Array(offer[at..<(at + 46)]) }
            let second = 128 + sound
            up = PerChannel { key($0 == .picture ? second : 36) }
            down = PerChannel { key($0 == .picture ? second + 46 : 82) }
        }

        /// The same for the client, in memory of its own.
        var offered: MediaOffer.Keys {
            func secret(_ bytes: [UInt8]) -> SecretBuffer {
                let buffer = SecretBuffer(count: bytes.count)
                for (index, byte) in bytes.enumerated() { buffer.pointer[index] = byte }
                return buffer
            }
            return MediaOffer.Keys(soundUp: secret(up.sound), soundDown: secret(down.sound),
                                   pictureUp: secret(up.picture), pictureDown: secret(down.picture))
        }
    }

    enum Label: Equatable, Sendable {
        /// `piece` of `pieces` packets of this strip.
        case strip(picture: Int, place: Int, piece: Int, pieces: Int, isKey: Bool)
        case sound
        case report(Int)
    }

    struct Datagram: Sendable {
        let flow: MediaChannel
        let label: Label
        /// Protected only when somebody reads it: of the minutes in which a
        /// client is away nearly everything is lost.
        private let make: @Sendable () -> [UInt8]
        var bytes: [UInt8] { make() }

        init(flow: MediaChannel, bytes: @autoclosure @escaping @Sendable () -> [UInt8], label: Label) {
            (self.flow, self.label, make) = (flow, label, bytes)
        }
    }

    /// One picture that was sent.
    struct Sent: Sendable, Equatable {
        var number: Int
        var time: UInt64
        var timeStamp: UInt32
        /// Its place in the film.
        var picture: Int
        var isKey: Bool
        /// How often video had begun anew.
        var round: Int
    }

    /// A datagram of the client's that passed the check.
    struct Heard: Sendable {
        struct Block: Equatable, Sendable {
            var source: UInt32
            var lost: Int
            var highest: UInt32
        }
        var time: UInt64
        var flow: MediaChannel
        var name: UInt32
        var number: UInt32
        var blocks: [Block]
        /// The format, 1 or 4, the source that is asked, and the number of
        /// format 4.
        var request: (format: UInt8, source: UInt32, number: UInt8?)?
    }

    static let second: UInt64 = 1_000_000_000
    private static let soundStep: UInt64 = 20_000_000

    // What it is.
    var film: Film
    private(set) var keys: Keys
    /// The identifiers of the client that its offer named (20.6): the Mac
    /// listens to them alone.
    private(set) var clientNames: PerChannel<UInt32>
    private(set) var firstSource: UInt32
    let soundSource: UInt32
    /// Bytes of a strip in one packet.
    var pieceBytes = 1_360
    /// Behind the end of a group comes the next one, and not a still screen.
    var goesOn = false
    var sendsSound = true
    /// What it plays, over and over: packets of real sound, one every 10
    /// milliseconds as from a real Mac. If there are none, the sound's packets
    /// are four bytes that are no sound, one every 20.
    var plays: [[UInt8]] = []
    private var played = 0
    var sendsReports = true
    /// Nothing moves on its screen at this time.
    var standsStill: @Sendable (UInt64) -> Bool = { _ in false }
    /// Nothing at all leaves at this time.
    var isSilent: @Sendable (UInt64) -> Bool = { _ in false }
    /// Strips that it leaves out, by the number of their picture and their
    /// place: the sequence numbers go on as if they had never been, and nothing
    /// behind them needs them (24.2, 33.18). The first strip of a key picture is
    /// always sent, because all that follows builds on it.
    var leavesOut: @Sendable (Int, Int) -> Bool = { _, _ in false }
    func leavesOut(_ number: Int, _ place: Int, inFilm picture: Int, of round: Int? = nil) -> Bool {
        let film = film(of: round ?? self.round)
        if let weave = film.weave { return weave.strips[4 * picture + place] == nil }
        return (place > 0 || !film.groups.contains { $0.lowerBound == picture }) && leavesOut(number, place)
    }
    var leftOutTakesNumber = false
    /// How long after request number so and so the key picture comes, in
    /// nanoseconds; nil for never.
    var answers: @Sendable (Int) -> UInt64? = { _ in 80_000_000 }
    /// How often it says on the main connection that it is there, for as long
    /// as there is video, whatever becomes of the packets; nil for never. Seen
    /// every 2.0 to 2.4 seconds (33.16).
    var signOfLife: UInt64? = 2_100_000_000
    /// Whether it writes everything down, which takes memory.
    var keepsRecords = true

    // What it does.
    private var begin: UInt64
    private var makers: PerChannel<PacketMaker>
    private var openers: PerChannel<PacketMaker>
    private var oldOpeners: PerChannel<PacketMaker>?
    private var nextTick: UInt64 = 0
    private var nextSound: UInt64
    private var nextReport: UInt64
    private var lastSign: UInt64
    private var tick: UInt64 = 0
    private let firstTimeStamp: UInt32
    /// The sequence numbers with the rounds they have made, by source.
    private var sequences: [UInt32: UInt64] = [:]
    private var reportNumber: UInt32 = 1
    private var sentPackets: PerChannel<UInt32> = PerChannel { _ in 0 }
    private var sentBytes: PerChannel<UInt32> = PerChannel { _ in 0 }
    private var number: UInt16
    private var group = 0
    private var inGroup = 0
    private var hasBegun = false
    /// How often video had begun anew.
    private(set) var round = 0
    private var filmsBefore: [Film] = []
    func film(of round: Int) -> Film { round < filmsBefore.count ? filmsBefore[round] : film }
    /// When key pictures that were asked for are due.
    private var due: [UInt64] = []
    private var random: SplitMix64Local

    // What it knows.
    private(set) var pictures: [Sent] = []
    /// The last of them, whether it keeps records or not.
    private(set) var recent: [Sent] = []
    private(set) var last: Sent?
    private(set) var heard: [Heard] = []
    private(set) var requests = 0
    /// Datagrams under an identifier it does not listen to.
    private(set) var strangers = 0
    /// When datagrams under the keys of the offer before came.
    private(set) var underOldKeys: [UInt64] = []
    /// Requests to another source than the first of its video.
    private(set) var misdirected = 0
    private(set) var problems: [String] = []
    private var numbers: PerChannel<Set<UInt32>> = PerChannel { _ in [] }

    /// Its first packet leaves at `begin`.
    init(film: Film = .long, seed: UInt64 = 1, begin: UInt64) {
        self.film = film
        self.begin = begin
        var random = SplitMix64Local(seed: seed &* 0x9E37_79B9_7F4A_7C15)
        keys = Keys(seed: random.next())
        let names = (UInt32(truncatingIfNeeded: random.next()), UInt32(truncatingIfNeeded: random.next()))
        clientNames = PerChannel { $0 == .picture ? names.0 : names.1 }
        firstSource = UInt32(truncatingIfNeeded: random.next())
        soundSource = UInt32(truncatingIfNeeded: random.next())
        firstTimeStamp = UInt32(truncatingIfNeeded: random.next())
        number = UInt16(truncatingIfNeeded: random.next())
        let keys = keys
        makers = PerChannel { PacketMaker(mediaKey: keys.down[$0]) }
        openers = PerChannel { PacketMaker(mediaKey: keys.up[$0]) }
        nextTick = begin
        nextSound = begin + 3_000_000
        // 0.9 seconds: after the first packets, and beside the pictures.
        nextReport = begin + 905_000_000
        lastSign = begin
        self.random = random
    }

    /// The video begins anew for another offer: new keys, new sources, a key
    /// picture (27, step 4). `names`: this offer named the client in another
    /// way.
    /// `keys`: those of the offer, in place of made-up ones.
    mutating func restart(film: Film, seed: UInt64, at time: UInt64, names: PerChannel<UInt32>? = nil,
                          keys offered: Keys? = nil) {
        filmsBefore.append(self.film)
        self.film = film
        if let names { clientNames = names }
        var random = SplitMix64Local(seed: seed)
        let made = Keys(seed: random.next())
        keys = offered ?? made
        let keys = keys
        makers = PerChannel { PacketMaker(mediaKey: keys.down[$0]) }
        oldOpeners = openers
        openers = PerChannel { PacketMaker(mediaKey: keys.up[$0]) }
        firstSource = UInt32(truncatingIfNeeded: random.next())
        sentPackets.picture = 0
        sentBytes.picture = 0
        number = UInt16(truncatingIfNeeded: random.next())
        group = 0
        inGroup = 0
        hasBegun = false
        round += 1
        due = []
        while begin + tick * Self.second / 60 < time { tick += 1 }
        nextTick = begin + tick * Self.second / 60
    }

    /// Before anything has left: the keys of the first offer, and the time of
    /// the first packet.
    mutating func take(_ offered: Keys, names: PerChannel<UInt32>?, at time: UInt64) {
        keys = offered
        if let names { clientNames = names }
        makers = PerChannel { PacketMaker(mediaKey: offered.down[$0]) }
        openers = PerChannel { PacketMaker(mediaKey: offered.up[$0]) }
        begin = time
        nextTick = time
        nextSound = time + 3_000_000
        nextReport = time + 905_000_000
        lastSign = time
    }

    /// As if it had gone on for so many packets of each strip, and nobody had
    /// been there to see them.
    mutating func skip(packets: Int) {
        for place in 0..<4 as Range<UInt32> { sequences[firstSource &+ place]? += UInt64(packets) }
        sentPackets.picture &+= UInt32(truncatingIfNeeded: packets)
        // Not the picture behind the last one that was seen.
        number &+= 4
        inGroup = min(inGroup + 1, film.groups[group].count - 1)
    }

    // MARK: What it sends

    /// When it has something to do.
    var next: UInt64 { min(nextTick, nextSound, nextReport) }

    /// Everything that leaves until `now`, in order.
    mutating func send(until now: UInt64) -> [(time: UInt64, datagram: Datagram)] {
        var out: [(time: UInt64, datagram: Datagram)] = []
        while next <= now {
            let time = next
            if time == nextTick {
                if !isSilent(time) { for datagram in picture(at: time) { out.append((time, datagram)) } }
                tick += 1
                nextTick = begin + tick * Self.second / 60
            } else if time == nextSound {
                if sendsSound, !isSilent(time) { out.append((time, sound(at: time))) }
                nextSound += plays.isEmpty ? Self.soundStep : Self.soundStep / 2
            } else {
                if sendsReports, !isSilent(time) {
                    for flow in MediaChannel.allCases { out.append((time, report(flow, at: time))) }
                }
                nextReport += Self.second
            }
        }
        return out
    }

    var nextSign: UInt64? { signOfLife.map { lastSign + $0 } }

    /// When it has given a sign of life until `now`, since it was last asked.
    mutating func signs(until now: UInt64) -> [UInt64] {
        var times: [UInt64] = []
        while let next = nextSign, next <= now {
            times.append(next)
            lastSign = next
        }
        return times
    }

    private mutating func picture(at time: UInt64) -> [Datagram] {
        let isAsked = due.contains { $0 <= time }
        due.removeAll { $0 <= time }
        let isAtTheEnd = inGroup == film.groups[group].count
        if hasBegun, isAsked || goesOn && isAtTheEnd && !standsStill(time) {
            // The encoder has only what is in the film: the next group.
            group = (group + 1) % film.groups.count
            inGroup = 0
        } else if hasBegun, standsStill(time) || isAtTheEnd {
            return []
        }
        hasBegun = true
        let picture = film.groups[group].lowerBound + inGroup
        let sent = Sent(number: (last?.number ?? -1) + 1, time: time,
                        timeStamp: firstTimeStamp &+ UInt32(truncatingIfNeeded: tick * 400), picture: picture,
                        isKey: inGroup == 0, round: round)
        inGroup += 1
        last = sent
        if keepsRecords { pictures.append(sent) }
        recent.append(sent)
        if recent.count > 200 { recent.removeFirst(100) }
        return (0..<4).flatMap { strip(film.strips[4 * picture + $0], $0, sent) }
    }

    /// One strip in its packets (23.2): the parameter sets together in one of
    /// type 48, the unit whole or in pieces of type 49, the decoding number in
    /// all of them, the marker on the last.
    private mutating func strip(_ units: [[UInt8]], _ place: Int, _ sent: Sent) -> [Datagram] {
        if leavesOut(sent.number, place, inFilm: sent.picture) {
            if leftOutTakesNumber { number &+= 1 }
            return []
        }
        let mark = PacketMaker.bytes(UInt64(number), 2)
        number &+= 1
        let sets = units.filter { (32...34).contains($0[0] >> 1) }
        var contents: [[UInt8]] = []
        if !sets.isEmpty {
            contents.append([96, 1] + mark + sets.flatMap { PacketMaker.bytes(UInt64($0.count), 2) + $0 })
        }
        for unit in units where !(32...34).contains(unit[0] >> 1) {
            guard unit.count > pieceBytes else {
                contents.append(unit[..<2] + mark + unit[2...])
                continue
            }
            for at in stride(from: 2, to: unit.count, by: pieceBytes) {
                let end = min(unit.count, at + pieceBytes)
                let edges: UInt8 = (at == 2 ? 0x80 : 0) | (end == unit.count ? 0x40 : 0)
                contents.append([98, 1, edges | unit[0] >> 1] + mark + unit[at..<end])
            }
        }
        return contents.enumerated().map { index, content in
            let label = Label.strip(picture: sent.number, place: place, piece: index, pieces: contents.count,
                                    isKey: sent.isKey)
            let bytes = media(content, type: 100, from: firstSource &+ UInt32(place), sent.timeStamp,
                              isLast: index == contents.count - 1, on: .picture, counts: place == 0)
            return Datagram(flow: .picture, bytes: bytes(), label: label)
        }
    }

    private mutating func sound(at time: UInt64) -> Datagram {
        let stamp = UInt32(truncatingIfNeeded: (time - begin) / (Self.soundStep / 2) * 480)
        let content = plays.isEmpty ? [1, 2, 3, 4] : plays[played % plays.count]
        played += 1
        let bytes = media(content, type: 101, from: soundSource, stamp, isLast: false, on: .sound, counts: true)
        return Datagram(flow: .sound, bytes: bytes(), label: .sound)
    }

    private mutating func media(_ content: [UInt8], type: UInt8, from source: UInt32, _ timeStamp: UInt32,
                                isLast: Bool, on flow: MediaChannel, counts: Bool) -> @Sendable () -> [UInt8] {
        // A source begins anywhere in its first round.
        let place = sequences[source] ?? random.next() % 0xfff0
        sequences[source] = place + 1
        var header = PacketMaker.header(source: source, sequence: UInt16(truncatingIfNeeded: place), time: timeStamp)
        header[1] = type | (isLast ? 0x80 : 0)
        if counts {
            sentPackets[flow] += 1
            // The whole packets with their tags, and not the payload alone
            // (26.5).
            sentBytes[flow] &+= UInt32(header.count + content.count + 10)
        }
        let (maker, head) = (makers[flow], header)
        return { maker.media(head, content, rollover: UInt32(place >> 16)) }
    }

    /// A sender report with one block, which names the client, and an empty
    /// name behind it: 64 bytes, 78 protected (26.5).
    private mutating func report(_ flow: MediaChannel, at time: UInt64) -> Datagram {
        let source = PacketMaker.bytes(UInt64(flow == .picture ? firstSource : soundSource), 4)
        var bytes: [UInt8] = [0x81, 200, 0, 12] + source
        bytes += PacketMaker.bytes(time / Self.second, 4) + PacketMaker.bytes(time % Self.second * 4, 4)
        bytes += [0, 0, 0, 0] + PacketMaker.bytes(UInt64(sentPackets[flow]), 4)
        bytes += PacketMaker.bytes(UInt64(sentBytes[flow]), 4)
        bytes += PacketMaker.bytes(UInt64(clientNames[flow]), 4) + [UInt8](repeating: 0, count: 20)
        bytes += [0x81, 202, 0, 2] + source + [1, 0, 0, 0]
        defer { if flow == .sound { reportNumber += 1 } }
        let (maker, plain, number) = (makers[flow], bytes, reportNumber)
        return Datagram(flow: flow, bytes: maker.report(plain, number: number), label: .report(Int(number)))
    }

    // MARK: What it hears

    /// A datagram of the client's has come.
    mutating func hear(_ bytes: [UInt8], on flow: MediaChannel, at time: UInt64) {
        guard let (plain, number) = open(bytes, openers[flow]) else {
            // The client changes its keys with the first packet under the
            // new ones.
            if let old = oldOpeners, open(bytes, old[flow]) != nil { return underOldKeys.append(time) }
            return complain("a report that fails its check")
        }
        // Some come out of order, and none twice.
        if !numbers[flow].insert(number).inserted { complain("report \(number) again") }
        guard var heard = read(plain, flow, time) else { return complain("a report that does not add up") }
        heard.number = number
        guard heard.name == clientNames[flow] else {
            strangers += 1
            if heard.request != nil { complain("a request under a name of its own") }
            return
        }
        if let request = heard.request {
            if flow != .picture { complain("a request on the sound's flow") }
            // Only the first one sends key pictures (24.2). What a Mac does
            // when another one is asked was not seen: here, nothing.
            guard request.source == firstSource else {
                misdirected += 1
                return
            }
            if let wait = answers(requests) { due.append(time + wait) }
            requests += 1
        }
        if keepsRecords { self.heard.append(heard) }
    }

    private mutating func complain(_ text: String) { if problems.count < 20 { problems.append(text) } }

    /// The other direction of `PacketMaker.report`, by the same second way.
    private func open(_ bytes: [UInt8], _ maker: PacketMaker) -> (plain: [UInt8], number: UInt32)? {
        guard bytes.count >= 8 + 14, bytes[0] >> 6 == 2 else { return nil }
        let body = Array(bytes.dropLast(10))
        guard PacketMaker.hmac(maker.keys[4], body).prefix(10) == bytes.suffix(10) else { return nil }
        let word = body.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        // All of ours are encrypted.
        guard word >> 31 == 1 else { return nil }
        let number = word & 0x7fff_ffff
        let hidden = body[8..<(body.count - 4)]
        let block = PacketMaker.block(salt: maker.keys[5], source: Array(body[4..<8]), number: UInt64(number))
        let stream = PacketMaker.stream(key: maker.keys[3], from: block, count: hidden.count)
        return (body[0..<8] + zip(hidden, stream).map { $0 ^ $1 }, number)
    }

    /// A receiver report first, a name behind it, then at most one request
    /// (26.2).
    private func read(_ plain: [UInt8], _ flow: MediaChannel, _ time: UInt64) -> Heard? {
        func word(_ at: Int) -> UInt32 { plain[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
        var heard = Heard(time: time, flow: flow, name: word(4), number: 0, blocks: [])
        var types: [UInt8] = []
        var at = 0
        while at < plain.count {
            guard plain.count - at >= 8, plain[at] >> 6 == 2 else { return nil }
            let length = 4 * (Int(plain[at + 2]) << 8 | Int(plain[at + 3])) + 4
            let count = plain[at] & 0x1f
            guard at + length <= plain.count, word(at + 4) == heard.name else { return nil }
            types.append(plain[at + 1])
            switch (plain[at + 1], count) {
            case (201, _):
                guard length == 8 + 24 * Int(count) else { return nil }
                for block in 0..<Int(count) {
                    let from = at + 8 + 24 * block
                    let lost = Int(Int32(bitPattern: word(from + 4) << 8) >> 8)
                    heard.blocks.append(Heard.Block(source: word(from), lost: lost, highest: word(from + 8)))
                }
            case (202, 1): guard length >= 12 else { return nil }
            case (206, 1):
                guard length == 12 else { return nil }
                heard.request = (1, word(at + 8), nil)
            case (206, 4):
                guard length == 20, word(at + 8) == 0 else { return nil }
                heard.request = (4, word(at + 12), plain[at + 16])
            default: return nil
            }
            at += length
        }
        return types == [201, 202] || types == [201, 202, 206] ? heard : nil
    }
}

/// A network with one direction: what it does with each datagram is the
/// test's to say.
struct Road: Sendable {
    enum Fate: Sendable {
        case arrives
        case lost
        /// So much later than usual, so behind others.
        case late(UInt64)
        /// Once as usual, and once more so much later.
        case twice(UInt64)
    }

    var delay: UInt64 = 2_000_000
    var fate: @Sendable (MediaMac.Datagram, UInt64) -> Fate = { _, _ in .arrives }
    /// Behind this datagram, which is the so many-th, the line falls silent for
    /// so long: nothing arrives, on neither flow, and then everything at once
    /// and in order (33.17). Nil for no pause.
    var pause: (@Sendable (MediaMac.Datagram, Int) -> UInt64?)?
    /// Until then the line is silent.
    private(set) var silentUntil: UInt64 = 0
    private(set) var pauses = 0
    private var count = 0
    private var underWay: [(time: UInt64, order: Int, datagram: MediaMac.Datagram)] = []
    private var order = 0
    /// Datagrams that never arrived, and those that came behind others.
    private(set) var lost = 0
    private(set) var late = 0

    init(fate: @escaping @Sendable (MediaMac.Datagram, UInt64) -> Fate = { _, _ in .arrives }) { self.fate = fate }

    /// When the next one arrives.
    var next: UInt64? { underWay.first?.time }

    mutating func put(_ datagram: MediaMac.Datagram, at time: UInt64) {
        defer {
            count += 1
            if let silence = pause?(datagram, count), time + delay >= silentUntil {
                silentUntil = time + delay + silence
                pauses += 1
            }
        }
        switch fate(datagram, time) {
        case .arrives: add(datagram, time + delay)
        case .lost: lost += 1
        case .late(let more):
            late += 1
            add(datagram, time + delay + more)
        case .twice(let more):
            add(datagram, time + delay)
            add(datagram, time + delay + more)
        }
    }

    private mutating func add(_ datagram: MediaMac.Datagram, _ time: UInt64) {
        order += 1
        let time = max(time, silentUntil)
        let at = underWay.lastIndex { $0.time <= time }.map { $0 + 1 } ?? 0
        underWay.insert((time, order, datagram), at: at)
    }

    mutating func take(until now: UInt64) -> [(time: UInt64, datagram: MediaMac.Datagram)] {
        let count = underWay.firstIndex { $0.time > now } ?? underWay.count
        defer { underWay.removeFirst(count) }
        return underWay[..<count].map { ($0.time, $0.datagram) }
    }
}

/// A `MediaMac` with two real sockets on the loopback and the real clock.
final class FakeMediaMac: Sendable {
    private struct State {
        var mac: MediaMac
        var road: Road
        var ports: PerChannel<UInt16>?
        var isOver = false
        /// Nothing gets through, in either direction.
        var isCutOff = false
        var sign: (@Sendable () -> Void)?
    }

    let picture = LoopbackSocket()!
    let sound = LoopbackSocket()!
    private let state: Mutex<State>
    private let done = DispatchSemaphore(value: 0)

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    init(_ mac: MediaMac, road: Road = Road()) { state = Mutex(State(mac: mac, road: road)) }

    var mac: MediaMac { state.withLock { $0.mac } }
    func change(_ body: (inout MediaMac) -> Void) { state.withLock { body(&$0.mac) } }
    /// From now on these do not arrive.
    func loses(_ isLost: @escaping @Sendable (MediaMac.Datagram) -> Bool) {
        state.withLock { $0.road.fate = { datagram, _ in isLost(datagram) ? .lost : .arrives } }
    }

    /// The network is gone, or there again.
    func cutOff(_ isCutOff: Bool) { state.withLock { $0.isCutOff = isCutOff } }

    /// Is called on its thread for each sign of life, which goes over the main
    /// connection.
    func onSign(_ sign: @escaping @Sendable () -> Void) { state.withLock { $0.sign = sign } }

    /// Sends to these ports from now on, until `stop`. Like the Mac it does
    /// not wait to hear from the client (21.2).
    func start(to ports: PerChannel<UInt16>) {
        state.withLock { $0.ports = ports }
        Thread.detachNewThread { [self] in
            while turn() {}
            done.signal()
        }
    }

    /// Sends nothing from the next turn on. Its thread ends by itself.
    func end() { state.withLock { $0.isOver = true } }

    /// It has been started, and nothing has ended it.
    var isSending: Bool { state.withLock { !$0.isOver && $0.ports != nil } }

    /// Its thread, if it was started, is over when this returns.
    func stop() {
        let wasStarted = state.withLock { state in
            defer { (state.isOver, state.ports) = (true, nil) }
            return state.ports != nil
        }
        if wasStarted { done.wait() }
    }

    private func turn() -> Bool {
        // Each of these waits half a millisecond when nothing is there.
        for flow in MediaChannel.allCases {
            while let packet = (flow == .picture ? picture : sound).receive(seconds: 0) {
                state.withLock { if !$0.isCutOff { $0.mac.hear(packet.bytes, on: flow, at: Self.now()) } }
            }
        }
        let (packets, ports, sign) = state.withLock {
            state -> ([MediaMac.Datagram], PerChannel<UInt16>?, (@Sendable () -> Void)?) in
            guard !state.isOver else { return ([], nil, nil) }
            let now = Self.now()
            for (time, datagram) in state.mac.send(until: now) where !state.isCutOff {
                state.road.put(datagram, at: time)
            }
            let hasSign = !state.mac.signs(until: now).isEmpty
            return (state.road.take(until: now).map(\.datagram), state.ports, hasSign ? state.sign : nil)
        }
        guard let ports else { return false }
        sign?()
        for packet in packets {
            (packet.flow == .picture ? picture : sound).send(packet.bytes, to: ports[packet.flow])
        }
        return true
    }
}
