import Foundation
import RemoteCore
@testable import PlusARD

/// `MediaRules` and a `MediaMac` with a network between them, and a clock that
/// jumps from one event to the next: minutes of a session in a second or two,
/// the same in every run and on every machine.
///
/// The decoder is a model that knows the film: it says so when it is given a
/// strip that is made from one that it has not had, which is what a real one
/// answers with an error or with damage. Most films say nothing of that in their
/// heads, and there each strip is made from the one before it.
final class MediaRun {
    /// What the model does with a strip.
    enum Decoding { case decodes, fails }

    struct Shown: Equatable {
        var time: UInt64
        var picture: MediaMac.Sent
        var isFirst: Bool
        /// The places with new rows.
        var places: Set<Int>
    }

    static let ms: UInt64 = 1_000_000
    static let begin: UInt64 = 5_000_000_000_000

    private(set) var now = MediaRun.begin
    var mac: MediaMac
    /// To the client, and back to the Mac.
    var road: Road
    var back = Road()
    var rules: MediaRules
    /// From the last strip of a picture to the picture.
    var decodingTime = 5 * MediaRun.ms
    var decoding: (MediaMac.Sent, _ place: Int) -> Decoding = { _, _ in .decodes }
    /// Never answers.
    var isDecoderGone = false
    /// From one picture to the next at the least, however many wait.
    var decodingPace: UInt64 = 0
    /// So many pictures wait for the decoder; with one more all are let go,
    /// and what follows until a key picture comes (row 69).
    var decoderRoom = Int.max
    /// The client is not run in this time, and its sockets keep what comes, ...
    var isAsleep: (UInt64) -> Bool = { _ in false }
    /// ... as long as they have room (row 89): for so many packets of the
    /// picture's strips, and for so many of the sound.
    var room = PerChannel { _ in Int.max }
    /// So far behind is all that is read, however much is: a client that is
    /// too slow.
    var behind: UInt64 = 0
    var keepsRecords = true
    /// Whole strips of one source are lost, and nothing comes of it any more
    /// that could show the hole. Then the rules may take them for left out, and
    /// the decoder refuses what needs them. Never one of which a packet came.
    /// And a picture is not known while each strip that was sent of it lacks its
    /// first packet: the next one may go to the decoder then.
    var mayBeMisled = false
    /// The strips of which a packet has been read, and of which the first has
    /// been, four numbers a picture.
    private var came: Set<Int> = []
    private var began: Set<Int> = []
    /// The real `StripDecoder` in place of the model, if the test sets it before
    /// the run. The film needs real parameter sets, and one whose heads can be read
    /// an `answer` of the test's.
    var timed: TimedDecoder?

    private(set) var shown: [Shown] = []
    private(set) var shownCount = 0
    private(set) var lastShown: Shown?
    /// The last one of which the Mac's strips were all there.
    private(set) var lastWhole: Shown?
    private(set) var failure: (time: UInt64, failure: MediaReceiver.Failure)?
    private(set) var firstPacketAt: UInt64?
    private(set) var sizes: [RemotePixelSize] = []
    /// Everything the client sent, with its time, and the requests among it.
    private(set) var sent: [(time: UInt64, flow: MediaChannel)] = []
    private(set) var asks: [UInt64] = []
    /// The packets of the sound that go on to the sound's own rules.
    private(set) var sounds: [(time: UInt64, round: Int, arrival: UInt64)] = []
    /// When the Mac was seen to take an offer for the lower limit.
    private(set) var takenAt: [UInt64] = []
    /// When it was found that the decoder does not go on behind a loss.
    private(set) var waits: [(time: UInt64, trouble: StripDecoder.Trouble)] = []
    /// What the real decoder complained of.
    private(set) var troubles: [String] = []
    /// The strips the decoder was given, with their pictures' times.
    var lastGiven: UInt32 { decoded.last?.timeStamp ?? 0 }
    private(set) var decoded: [(timeStamp: UInt32, hostTime: RemoteVideoPicture.HostTime?)] = []
    private(set) var problems: [String] = []

    /// Pictures of which a packet did not come, or came later than anybody
    /// waits, or which the decoder could not read; and the last key picture
    /// that the decoder was given. Together they say whether a request has a
    /// reason.
    private(set) var damaged: [Int] = []
    private var lastKey = -1
    private var asked = 0
    /// The first picture of the newest round.
    private var beginning = (round: -1, picture: -1)
    /// Requests without one, by their time.
    private(set) var needless: [Int] = []

    /// Nothing gets through in this time, on neither connection.
    private var gap: Range<UInt64> = 0..<0
    private var wait: UInt64 = 0
    /// When the Mac's signs of life are here.
    private var signs: [UInt64] = []

    /// The strip the decoder had last, as its place in the film, and the
    /// round it was of.
    private var lastStrip: (round: Int, index: Int)?
    /// Where the heads say what a strip is made from: those that it has decoded
    /// since the last key picture, four numbers a picture of the run.
    private var whole: Set<Int> = []
    /// By the number of a picture, what the decoder was given of it.
    private var places: [Int: Set<Int>] = [:]
    /// The places of which this round has shown rows, or could.
    private var rows: (round: Int, places: Set<Int>)?
    private var strips = 0
    private var skipsToKeyPicture = false
    /// Where the last strip's picture stands in `mac.pictures`.
    private var place = 0
    /// What waits in the two sockets, and how many packets with `room`'s
    /// measure are among it.
    private struct Socket {
        var packets: ArraySlice<(time: UInt64, datagram: MediaMac.Datagram)> = []
        var counted = 0
    }
    private var sockets = [Socket](repeating: Socket(), count: MediaChannel.allCases.count)
    /// So many packets of a flow are read in one go (row 90).
    var readings: Int
    /// What the decoder will say, and when.
    private var said: [(time: UInt64, picture: MediaMac.Sent, isWhole: Bool)] = []
    private var plan: [(time: UInt64, work: (MediaRun) -> Void)] = []
    /// What the real one said while it was given a strip.
    private var later: [StripDecoder.Event] = []
    /// For the owner's overlay.
    private(set) var stats: [(time: UInt64, figures: RemoteVideoStats)] = []

    init(mac: MediaMac = MediaMac(begin: MediaRun.begin + 200 * MediaRun.ms), limits: ARDLimits = .standard,
         road: Road = Road()) {
        self.mac = mac
        self.road = road
        readings = limits.flowReadings
        rules = MediaRules(limits: limits, name: Array("0123456789ab".utf8), strangers: PerChannel { _ in 7 },
                           at: MediaRun.begin)
    }

    /// An offer with the Mac's present keys, and its answer.
    func offer(names: Bool = true, size: RemotePixelSize = RemotePixelSize(width: 128, height: 128),
               isAnswered: Bool = true) {
        let round = MediaReceiver.Round(keys: mac.keys.offered, size: size, names: names ? mac.clientNames : nil)
        act { $0.rules.begin(round, at: $0.now, &$1) }
        if isAnswered { act { run, _ in run.rules.answered(at: run.now) } }
    }

    /// One more offer for the video that runs, with these keys and the lower
    /// limit. What the Mac makes of it is the test's to say.
    func offerLowerRate(_ keys: MediaMac.Keys, size: RemotePixelSize = RemotePixelSize(width: 128, height: 128)) {
        let round = MediaReceiver.Round(keys: keys.offered, size: size, isLow: true, isForRate: true)
        act { $0.rules.begin(round, at: $0.now, &$1) }
    }

    /// Does this at that time from the beginning.
    func at(_ time: UInt64, _ work: @escaping (MediaRun) -> Void) {
        plan.append((MediaRun.begin + time, work))
        plan.sort { $0.time < $1.time }
    }

    /// The network is gone in this time, counted from the beginning. What the
    /// Mac says on the main connection meanwhile is there `wait` after it, all
    /// at once: TCP sends it again.
    func cutOff(from begin: UInt64, to end: UInt64, wait: UInt64 = 0) {
        let gap = Self.begin + begin..<Self.begin + end
        (self.gap, self.wait) = (gap, wait)
        let (there, back) = (road.fate, self.back.fate)
        road.fate = { gap.contains($1) ? .lost : there($0, $1) }
        self.back.fate = { gap.contains($1) ? .lost : back($0, $1) }
    }

    /// Something that is no packet, and then what the receiver does behind
    /// everything: it reads both sockets, and what is due by then follows.
    func act(_ work: (MediaRun, inout [MediaRules.Action]) -> Void) {
        var actions: [MediaRules.Action] = []
        work(self, &actions)
        arrive()
        goOn(&actions)
    }

    /// The Mac sends so many packets of each strip while the client does not
    /// run, and none of them finds room in its sockets.
    func skip(packets: Int) {
        mac.skip(packets: packets)
        damaged.append((mac.last?.number ?? -1) + 1)
    }

    func problem(_ text: String) { if problems.count < 20 { problems.append("\(text) at \((now - Self.begin) / Self.ms) ms") } }

    /// Until so long after the beginning.
    func run(until end: UInt64) {
        let end = Self.begin + end
        while true {
            let due = isAsleep(now) ? nil : rules.deadline
            let next = [mac.next, road.next, back.next, due, said.first?.time, plan.first?.time, mac.nextSign, signs.first,
                        timed?.next]
                .compactMap { $0 }.min()!
            guard max(now, next) <= end else { break }
            now = max(now, next)
            while let first = plan.first, first.time <= now {
                plan.removeFirst()
                first.work(self)
            }
            for (time, datagram) in mac.send(until: now) {
                let (lost, late) = (road.lost, road.late)
                road.put(datagram, at: time)
                guard case .strip(let picture, _, _, _, _) = datagram.label else { continue }
                // Behind a source's very first packet, the client cannot know
                // that one before it is on its way (23.3, item 7).
                if picture != beginning.picture, mac.last?.round != beginning.round {
                    beginning = (mac.last!.round, picture)
                }
                if road.lost > lost || road.late > late && picture == beginning.picture { damaged.append(picture) }
            }
            for time in mac.signs(until: now) {
                // In their order, as in every stream.
                signs.append(max(signs.last ?? 0, gap.contains(time) ? gap.upperBound + wait : time + road.delay))
            }
            for (time, datagram) in back.take(until: now) { mac.hear(datagram.bytes, on: datagram.flow, at: time) }
            if isAsleep(now) {
                // What came waits: its time is the time of its arrival.
                while isAsleep(now) { now += Self.ms }
                continue
            }
            while let first = signs.first, first <= now {
                signs.removeFirst()
                act { run, _ in run.rules.macSpoke(at: run.now) }
            }
            receive()
            while let next = timed?.next, next <= now { hear(timed!.finish()) }
            while let first = said.first, first.time <= now {
                said.removeFirst()
                if first.isWhole { speak(first.picture) } else { trouble(about: first.picture.timeStamp) }
            }
            if let deadline = rules.deadline, deadline <= now {
                act { _, _ in }
                if let deadline = rules.deadline, deadline <= now {
                    // It tries again, and that takes its time.
                    guard behind == 0 else { now += Self.ms; continue }
                    problem("a time that does not pass")
                    return
                }
            }
            if problems.count >= 20 { return }
        }
        now = end
    }

    /// A request is about to leave: something that was sent must be missing
    /// that no key picture has made good.
    private func judgeRequest() {
        damaged.removeAll { $0 < lastKey }
        if damaged.isEmpty { needless.append(Int((now - Self.begin) / Self.ms)) }
    }

    /// What has arrived goes into the sockets, and each of them has its turn
    /// until both are empty.
    private func receive() {
        arrive()
        while sockets.contains(where: { !$0.packets.isEmpty }) {
            for flow in MediaChannel.allCases where !sockets[flow.rawValue].packets.isEmpty { turn(flow) }
        }
        for flow in MediaChannel.allCases { sockets[flow.rawValue].counted = 0 }
    }

    private func arrive() {
        for (time, datagram) in road.take(until: now) {
            let socket = datagram.flow.rawValue
            var picture: Int?
            if case .strip(let number, _, _, _, _) = datagram.label { picture = number }
            guard sockets[socket].counted < room[datagram.flow] else {
                if let picture { damaged.append(picture) }
                continue
            }
            sockets[socket].packets.append((time, datagram))
            if picture != nil || datagram.label == .sound { sockets[socket].counted += 1 }
        }
    }

    /// As in `MediaReceiver`: row 90's part of this socket, then as much of
    /// both, and the time goes no further than what was read.
    private func turn(_ flow: MediaChannel) {
        var actions: [MediaRules.Action] = []
        _ = read(flow, &actions)
        goOn(&actions)
    }

    private func goOn(_ actions: inout [MediaRules.Action]) {
        let until = MediaChannel.allCases.map { read($0, &actions) }.min()!
        rules.pass(at: now, readUntil: until, &actions)
        carryOut(actions)
        guard !later.isEmpty else { return }
        let events = later
        later = []
        hear(events)
    }

    /// Until when nothing is left unread.
    private func read(_ flow: MediaChannel, _ actions: inout [MediaRules.Action]) -> UInt64 {
        let packets = sockets[flow.rawValue].packets.prefix(readings)
        sockets[flow.rawValue].packets.removeFirst(packets.count)
        for (time, datagram) in packets {
            if mayBeMisled, case .strip(let number, let place, let piece, _, _) = datagram.label {
                came.insert(4 * number + place)
                if piece == 0 { began.insert(4 * number + place) }
            }
            rules.receive(FlowPacket(bytes: datagram.bytes, arrival: time), on: flow, at: now, &actions)
        }
        // A bound that is reached says that there may be more.
        return packets.count == readings ? packets.last!.time : now - behind
    }

    private func carryOut(_ actions: [MediaRules.Action]) {
        for action in actions {
            if failure != nil { problem("an action behind the last one") }
            switch action {
            case .firstPacket:
                if firstPacketAt != nil { problem("a second first packet") }
                firstPacketAt = now
            case .send(let bytes, let flow):
                if rules.counts.keyPicturesAsked > asked {
                    asked = rules.counts.keyPicturesAsked
                    if keepsRecords { asks.append(now) }
                    judgeRequest()
                }
                if keepsRecords { sent.append((now, flow)) }
                back.put(MediaMac.Datagram(flow: flow, bytes: bytes, label: .sound), at: now)
            case .expect(let size):
                sizes.append(size)
                timed?.expect(size)
            case .decode(let strip): decode(strip)
            case .leftOut(let places, let timeStamp): leaveOut(places, of: timeStamp)
            case .rateLowered: takenAt.append(now)
            case .waitsBehindLoss(let trouble): waits.append((now, trouble))
            case .stats(let figures): stats.append((now, figures))
            case .sound(_, let round, let arrival): if keepsRecords { sounds.append((now, round, arrival)) }
            case .fail(let failure): self.failure = (now, failure)
            }
        }
    }

    // MARK: The model of a decoder

    private func decode(_ strip: StripDecoder.Strip) {
        guard let picture = picture(strip.timeStamp) else { return problem("a strip of a picture that nobody sent") }
        let index = 4 * picture.picture + strip.place
        // The three lower strips of a key picture can do without their
        // parameter sets (23.3, item 1).
        let film = mac.film(of: picture.round)
        let sent = film.strips[index]
        guard strip.units == sent || strip.place > 0 && strip.units == sent.suffix(1)
            || picture.round != mac.round else { return problem("a strip that is not as it was sent") }
        let isKey = strip.isKeyPicture
        if isKey { lastKey = picture.number }
        places[picture.number, default: []].insert(strip.place)
        if places.count > 1_000 { places = places.filter { $0.key > picture.number - 500 } }
        if let weave = film.weave { return decodeWoven(strip, picture, index, weave, isKey: isKey) }
        // The last one in front of it that the Mac did not leave out.
        var needed = index - 1
        while needed > 0, mac.leavesOut(picture.number - picture.picture + needed / 4, needed % 4, inFilm: needed / 4) { needed -= 1 }
        if !isKey, lastStrip?.round != picture.round || lastStrip?.index != needed {
            // Strips in this film and those of the whole run.
            let offset = 4 * (picture.number - picture.picture)
            let after = lastStrip?.round == picture.round ? lastStrip!.index + 1 : 0
            guard mayBeMisled, after <= needed, (after...needed).contains(where: {
                !began.contains(offset + $0) && !mac.leavesOut((offset + $0) / 4, $0 % 4, inFilm: $0 / 4)
            }) else { return problem("a strip without the one it depends on") }
            if strips > 0 { said.append((now + decodingTime, picture, false)) }
            strips = -1_000
            return
        }
        lastStrip = (picture.round, index)
        if keepsRecords { decoded.append((strip.timeStamp, strip.hostTime)) }
        guard !isDecoderGone else { return }
        if let timed { return later += timed.decode(strip, index, needs: needed, at: now) }
        skipsToKeyPicture = skipsToKeyPicture && !isKey
        guard !skipsToKeyPicture else { return said.append((now, picture, false)) }
        strips = isKey ? 1 : strips + 1
        guard decoding(picture, strip.place) == .decodes else {
            strips = -1_000
            damaged.append(picture.number)
            return said.append((now + decodingTime, picture, false))
        }
        guard strip.place == 3, leftOut(of: picture).isEmpty else { return }
        rows = (picture.round, [0, 1, 2, 3])
        say(picture)
    }

    /// The same for a film whose heads say what each strip is made from. Behind an
    /// error it refuses everything until the next key picture (25.4).
    private func decodeWoven(_ strip: StripDecoder.Strip, _ picture: MediaMac.Sent, _ index: Int, _ weave: Weave,
                             isKey: Bool) {
        let offset = 4 * (picture.number - picture.picture)
        if isKey { (whole, strips) = ([], 0) }
        let missing = strips < 0 || skipsToKeyPicture && !isKey ? [] : weave.strips[index]!.uses.map { offset + $0 }
            .filter { !whole.contains($0) }
        if !missing.isEmpty, !(mayBeMisled && missing.contains { !began.contains($0) }) {
            problem("strip \(strip.place) of picture \(picture.number) without \(missing)")
        }
        if keepsRecords { decoded.append((strip.timeStamp, strip.hostTime)) }
        // It says nothing any more, so nobody can tell that it has not got this one.
        guard !isDecoderGone else { whole.insert(offset + index); return }
        if let timed {
            whole.insert(offset + index)
            return later += timed.decode(strip, index, at: now)
        }
        skipsToKeyPicture = skipsToKeyPicture && !isKey
        guard !skipsToKeyPicture else { return said.append((now, picture, false)) }
        guard strips >= 0, missing.isEmpty, decoding(picture, strip.place) == .decodes else {
            if strips >= 0 { damaged.append(picture.number) }
            strips = -1
            return said.append((now + decodingTime, picture, false))
        }
        whole.insert(offset + index)
        strips = 1
        guard places[picture.number]?.count == 4 else { return }
        rows = (picture.round, [0, 1, 2, 3])
        say(picture)
    }

    private func leftOut(of picture: MediaMac.Sent) -> [Int] {
        (0..<4).filter { mac.leavesOut(picture.number, $0, inFilm: picture.picture, of: picture.round) }
    }

    private func leaveOut(_ places: [Int], of timeStamp: UInt32) {
        guard let picture = picture(timeStamp) else { return problem("the end of a picture that nobody sent") }
        // All that the decoder was not given, and nothing else.
        let given = self.places[picture.number] ?? []
        if !given.isDisjoint(with: places) || given.count + places.count != 4 {
            problem("\(places) of picture \(picture.number) are said not to come, and \(given.sorted()) came")
        }
        // More than the Mac left out only behind a loss that no key picture has
        // made good.
        if !Set(places).subtracting(leftOut(of: picture)).isEmpty, !mayBeMisled,
           !damaged.contains(where: { $0 >= lastKey && $0 <= picture.number }) {
            problem("\(places) of picture \(picture.number) are said to be left out")
        }
        guard !isDecoderGone else { return }
        if let timed { return later += timed.leaveOut(places, of: timeStamp, at: now) }
        guard !skipsToKeyPicture, strips > 0 else { return }
        // Without old rows for the hole nothing is told yet.
        rows = (picture.round, (rows?.round == picture.round ? rows?.places ?? [] : []).union(Set(0..<4).subtracting(places)))
        if rows?.places.count == 4 { say(picture) }
    }

    private func say(_ picture: MediaMac.Sent) {
        said.append((max(now + decodingTime, (said.last?.time ?? 0) + decodingPace), picture, strips > 0))
        guard said.count > decoderRoom else { return }
        // Two pictures are inside, and the rest waits.
        damaged += said.dropFirst(2).map(\.picture.number)
        said.removeLast(said.count - 2)
        said.append((said.last?.time ?? now, picture, false))
        skipsToKeyPicture = true
    }

    /// Two pictures of one time stamp do not come close to each other.
    private func picture(_ timeStamp: UInt32) -> MediaMac.Sent? {
        if let last = mac.last, last.timeStamp == timeStamp { return last }
        if let recent = mac.recent.last(where: { $0.timeStamp == timeStamp }) { return recent }
        // They come in the order in which they were sent.
        guard let next = mac.pictures[place...].firstIndex(where: { $0.timeStamp == timeStamp })
            ?? mac.pictures.lastIndex(where: { $0.timeStamp == timeStamp }) else { return nil }
        place = next
        return mac.pictures[next]
    }

    private func hear(_ events: [StripDecoder.Event]) {
        for event in events {
            switch event {
            case .picture(let picture): if let picture = self.picture(picture.timeStamp) { speak(picture) }
            case .needsKeyPicture(let trouble, let timeStamp):
                troubles.append("\(trouble)")
                self.trouble(trouble, about: timeStamp)
            case .failed(let failure): act { run, actions in run.rules.fail(MediaReceiver.failure(for: failure), &actions) }
            }
        }
    }

    /// The decoder is in trouble with a strip of this picture.
    func trouble(_ trouble: StripDecoder.Trouble = .decoder(-12909), about timeStamp: UInt32) {
        act { $0.rules.decoderIsInTrouble(trouble, about: timeStamp, at: $0.now, &$1) }
    }
    /// The same, by the picture's number.
    func trouble(_ trouble: StripDecoder.Trouble = .decoder(-12909), about picture: Int) {
        guard let sent = mac.pictures.first(where: { $0.number == picture }) else { return problem("trouble about nothing") }
        self.trouble(trouble, about: sent.timeStamp)
    }

    private func speak(_ picture: MediaMac.Sent) {
        act { run, actions in
            guard case .show(let isFirst) = run.rules.decoded(picture.timeStamp, at: run.now, &actions) else { return }
            let shown = Shown(time: run.now, picture: picture, isFirst: isFirst, places: run.places[picture.number] ?? [])
            if let last = run.lastShown, last.picture.number >= picture.number { run.problem("a picture out of order") }
            run.lastShown = shown
            if shown.places.count + run.leftOut(of: picture).count == 4 { run.lastWhole = shown }
            run.shownCount += 1
            if run.keepsRecords { run.shown.append(shown) }
        }
    }

    // MARK: What a test asks

    /// The requests the Mac took, in milliseconds from the beginning.
    var requests: [(time: Int, format: UInt8, number: UInt8?)] {
        mac.heard.compactMap { heard in
            heard.request.map { (Int((heard.time - Self.begin) / Self.ms), $0.format, $0.number) }
        }
    }

    var allProblems: [String] { problems + mac.problems }

    /// What the Mac has sent and the client can have shown by now.
    var due: [MediaMac.Sent] {
        mac.recent.filter { $0.time + road.delay + decodingTime <= now }
    }

    /// Whether the screen shows what the Mac showed last.
    var isUpToDate: Bool { lastShown?.picture.number == due.last?.number }

    /// The pictures with old rows where the Mac left nothing out.
    var patched: [Shown] { shown.filter { !Set(0..<4).subtracting($0.places).isSubset(of: leftOut(of: $0.picture)) } }

    /// Every picture that was sent was shown.
    var hasShownAll: Bool { isUpToDate && shown.map(\.picture.number) == Array(0..<shown.count) }
}
