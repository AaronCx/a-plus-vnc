import Foundation
@testable import PlusARD

/// What a `FakeMac` does with media offers (docs/protocol/ard.md 20): it
/// reads the keys out of an offer, says what a test wants it to say, and has a
/// `FakeMediaMac` send video under these keys to the ports of the client.
///
/// The client's ports come from the test, through `MediaTools.opened`: a
/// real Mac sends to 5900 and 5901, which on this machine belong to others.
final class MediaPlay: @unchecked Sendable {
    enum Reply: Sendable {
        case answer
        /// An answer whose lengths do not add up.
        case nonsense
        /// An answer without a block for the picture.
        case withoutPicture
        /// It will not: two numbers in the place of an answer's (20.7).
        case refusal
        /// The packed parts alone, as a Mac answers proposals like our own
        /// (20.7).
        case bare
    }

    enum End: Sendable { case close, network }

    /// What it does with an offer that comes while its video runs. Only `takes`
    /// was seen (33.19).
    enum Further: Sendable {
        /// The video begins anew under the offer's keys, from new sources.
        case takes
        /// Not a word, and the video goes on.
        case ignores
        case refuses
        /// Not a word, and the video goes on. When an offer for another display
        /// comes it refuses this one first, as it answers one after the other
        /// (29.5), and then answers that one.
        case refusesLate
        /// An answer without the picture, and the video goes on.
        case answersWithoutPicture
        /// It ends its video and says nothing.
        case ends
    }

    /// Set before the connection.
    struct Habits: Sendable {
        /// What it says to each offer; an empty list for nothing.
        var replies: [Reply] = [.answer]
        var sendsVideo = true
        /// Protects its packets with keys that nobody has offered.
        var hasWrongKeys = false
        /// How many offers it takes; the others get no answer and no video.
        var offersTaken = Int.max
        /// Where the client's identifiers come from: its proposals name them.
        var names: PerChannel<UInt32>? = MediaPlay.names
        /// The client makes its proposals itself. Then they are read as a Mac
        /// would read them, and it listens to the identifiers they name.
        var readsProposals = false
        /// So many seconds after an offer it says what it says. A real one was
        /// seen to take up to 4 for a refusal (33.16).
        var answersAfter = 0.0
        /// The connection ends in place of an answer: the Mac closes it, or
        /// the network breaks.
        var endsAtOffer: End?
        var further = Further.takes
    }

    /// For a client that is handed no proposals.
    static let own: Habits = {
        var habits = Habits()
        (habits.replies, habits.names, habits.readsProposals) = ([.bare], nil, true)
        return habits
    }()

    /// What the proposals of `proposals` name, and their made-up bytes.
    static let names = PerChannel<UInt32> { $0 == .picture ? 0x0a0b_0c0d : 0x0102_0304 }
    static let proposals = MediaProposals(sound: [UInt8](repeating: 0xa1, count: 90),
                                          picture: [UInt8](repeating: 0xb2, count: 170),
                                          names: MediaProposals.Names(sound: names.sound, picture: names.picture))

    let fake: FakeMediaMac
    let habits: Habits
    private let films: [Int: Film]
    private let lock = NSLock()
    private var clientPorts: PerChannel<UInt16>?
    private var isStarted = false
    private var isSilent: (@Sendable (UInt64) -> Bool)?
    private var owesRefusal = false
    private var offered: [[UInt8]] = []
    private var proposed: [(sound: ReadProposal, picture: ReadProposal)] = []
    private var complaints: [String] = []

    /// `films`: what it shows on a display of so many rows of pixels. On any
    /// other it shows nothing.
    init(_ habits: Habits = Habits(), films: [Int: Film] = MediaPlay.films, road: Road = Road()) {
        self.habits = habits
        self.films = films
        fake = FakeMediaMac(MediaMac(film: MediaPlay.film, begin: FakeMediaMac.now()), road: road)
        fake.change { $0.goesOn = true }
    }

    /// Strips that only a scripted decoder takes, of 128 by 32 pixels, so of a
    /// video of 128 by 128.
    static let film = Film.made(pictures: 600, groups: 8, bytes: 60, keyBytes: 200, sets: CarriedStrips.small.sets)
    /// And of one of 128 by 192.
    static let films = [128: film, 192: Film.made(pictures: 600, groups: 8, bytes: 60, keyBytes: 200,
                                                  sets: CarriedStrips.tall.sets)]

    /// How many offers have come, and whether two of them held the same keys.
    var offers: Int { locked { offered.count } }
    var hasSeenAKeyTwice: Bool {
        locked {
            let keys = offered.compactMap { MediaMac.Keys(offer: $0) }.flatMap { [$0.up.picture, $0.up.sound,
                                                                                 $0.down.picture, $0.down.sound] }
            return Set(keys).count != keys.count
        }
    }
    /// The proposals of each offer, for a Mac that reads them.
    var proposals: [(sound: ReadProposal, picture: ReadProposal)] { locked { proposed } }
    /// The bits a second in a proposal's six rates (20.6).
    static func rates(_ proposal: ReadProposal) throws -> [UInt64] {
        try WireReader.leaves(of: proposal.message, inside: ["9"]).compactMap { leaf in
            guard leaf.way == "9.2", case .number(let rate) = leaf.value else { return nil }
            return rate
        }
    }
    /// What was wrong with an offer.
    var problems: [String] { locked { complaints } + fake.mac.problems }

    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// The client has opened its sockets.
    func opened(_ receiver: MediaReceiver) {
        let ports = PerChannel { receiver.localPort($0) }
        locked { clientPorts = ports }
    }

    /// Where it sends from and listens. A real one has 5900 and 5901.
    var ports: PerChannel<UInt16> { PerChannel { $0 == .picture ? fake.picture.port : fake.sound.port } }

    /// The data of 1010 that names the ports, 38 bytes (20.1).
    var announcement: [UInt8] {
        func port(_ port: UInt16) -> [UInt8] { [UInt8(port >> 8), UInt8(port & 0xff), 0, 0, 0, 1] }
        return [0, 36, 0, 1, 0, 1, 0, 0, 0, 0] + port(ports.sound) + port(ports.picture)
            + [UInt8](repeating: 0, count: 16)
    }

    /// Runs inside the `FakeMac`: a media offer has come, for a display of so
    /// many rows. What it says to it.
    func offered(_ message: [UInt8], rows: Int) -> [[UInt8]] {
        locked {
            offered.append(message)
            guard let keys = MediaMac.Keys(offer: message) else {
                complaints.append("an offer that does not add up")
                return []
            }
            let proposals = Self.proposals
            if habits.readsProposals {
                guard take(proposalsOf: message) else { return [] }
            } else if message[128..<(128 + proposals.sound.count)] != proposals.sound[...]
                || message.suffix(proposals.picture.count) != proposals.picture[...] {
                complaints.append("proposals that are not ours")
            }
            guard offered.count <= habits.offersTaken else { return [] }
            // Its video runs, and no display has changed.
            if isStarted, isSilent == nil {
                switch habits.further {
                case .takes: break
                case .ignores: return []
                case .refuses: return [Self.data(.refusal)]
                case .refusesLate:
                    owesRefusal = true
                    return []
                case .answersWithoutPicture: return [Self.data(.withoutPicture)]
                case .ends:
                    fake.change { $0.isSilent = { _ in true } }
                    return []
                }
            }
            if habits.sendsVideo, let film = films[rows] {
                send(film, under: habits.hasWrongKeys ? MediaMac.Keys(seed: 99) : keys)
            }
            defer { owesRefusal = false }
            return ((owesRefusal ? [.refusal] : []) + habits.replies).map(Self.data)
        }
    }

    /// Under the lock. Reads both proposals out of an offer (20.3).
    private func take(proposalsOf message: [UInt8]) -> Bool {
        let sizes = [10, 12].map { Int(message[$0]) << 8 | Int(message[$0 + 1]) }
        guard message.count == 220 + sizes[0] + sizes[1],
              let sound = try? ReadProposal(Array(message[128..<(128 + sizes[0])])), sound.isSound,
              let picture = try? ReadProposal(Array(message.suffix(sizes[1]))), !picture.isSound else {
            complaints.append("proposals that cannot be read")
            return false
        }
        proposed.append((sound, picture))
        return true
    }

    /// Under the lock.
    private func send(_ film: Film, under keys: MediaMac.Keys) {
        guard let clientPorts else { return complaints.append("an offer before the sockets are open") }
        let now = FakeMediaMac.now() + 5_000_000
        let isFirst = !isStarted
        let number = UInt64(offered.count)
        let names = proposed.last.map { last in PerChannel { $0 == .picture ? last.picture.source : last.sound.source } }
            ?? habits.names
        fake.change { mac in
            if let isSilent { mac.isSilent = isSilent }
            if isFirst {
                mac.film = film
                mac.take(keys, names: names, at: now)
            } else {
                mac.restart(film: film, seed: 100 + number, at: now, keys: keys)
            }
        }
        isSilent = nil
        isStarted = true
        if isFirst { fake.start(to: clientPorts) }
    }

    /// Its display changes: the video ends until there is another offer (18.5).
    func displayChanges() {
        locked {
            guard isStarted, isSilent == nil else { return }
            isSilent = fake.mac.isSilent
            fake.change { $0.isSilent = { _ in true } }
        }
    }

    /// Its display sleeps: no picture comes, and no request for one is answered,
    /// and everything else goes on. When it wakes all of it ends until there is
    /// another offer (27), unless it `goesOn`.
    func displaySleeps(_ isAsleep: Bool, goesOn: Bool) {
        fake.change { mac in
            mac.standsStill = { _ in isAsleep }
            mac.answers = { _ in isAsleep ? nil : 80_000_000 }
        }
        if !isAsleep, !goesOn { displayChanges() }
    }

    /// The Mac stops at once when a client goes that had encoding 1010 on its
    /// list (20.1).
    func connectionEnded() { fake.end() }

    /// Its packets are on their way to the client.
    var isSending: Bool { fake.isSending }

    func stop() { fake.stop() }

    static func data(_ reply: Reply) -> [UInt8] {
        func list(_ count: Int) -> [UInt8] {
            (try? MediaAnswerTests.binary(["avcMediaStreamNegotiatorMediaBlob": Data(repeating: 0x51, count: count),
                                           "avcMediaStreamOptionRemoteEndpointInfo": Data(repeating: 0x52, count: 37)])) ?? []
        }
        switch reply {
        case .answer: return MediaAnswerTests.answer(list(142), list(289))
        case .bare: return MediaAnswerTests.answer(MediaAnswerTests.bare(145), MediaAnswerTests.bare(187))
        case .withoutPicture: return MediaAnswerTests.answer(list(142), [])
        case .refusal:
            // 16 bytes. What a Mac has behind the two numbers was not
            // written down.
            return [0, 14, 0, 3, 0, 1] + [UInt8](repeating: 0, count: 10)
        case .nonsense:
            var data = MediaAnswerTests.answer(list(142), list(289))
            // The sound's block says that it is longer than it is.
            data[11] ^= 1
            return data
        }
    }
}
