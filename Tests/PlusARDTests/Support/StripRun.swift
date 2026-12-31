import CoreMedia
import CoreVideo
import Foundation
import RemoteCore
import Synchronization
import VideoToolbox
@testable import PlusARD

/// A decoder that does what the test says, in place of the system's: it keeps
/// every strip it is given until the test answers for it, or answers at once
/// by a rule.
final class ScriptedDecoder: Sendable {
    /// One strip that was given to a session.
    struct Given: Sendable {
        var session: Int
        /// The strip's tag: the byte behind the first unit's header.
        var tag: UInt8
        /// Its place in a film without video (`Film.made`), or in one whose heads can
        /// be read (`Film.woven`).
        var mark: Int
        var wovenMark: Int
        var isKey: Bool
        var width: Int
        var height: Int
        var done: @Sendable (DecodedStrip) -> Void
    }

    private struct State {
        var opened: [Int] = []
        var ended: [Int] = []
        // Without `done`, which holds the strip decoder.
        var tags: [UInt8] = []
        var sessions: [Int] = []
        var unanswered: [Given] = []
        var refusals: [OSStatus] = []
        var acceptsAnything = false
        var rule: (@Sendable (Given) -> DecodedStrip?)?
        var mostInside = 0
        var isOutside = false
    }

    private let state = Mutex(State())

    /// The heights of the strips for which sessions were made, in order.
    var opened: [Int] { state.withLock { $0.opened } }
    /// The sessions that were ended, by number from 0 on.
    var ended: [Int] { state.withLock { $0.ended } }
    /// Every strip's tag, in the order given.
    var tags: [UInt8] { state.withLock { $0.tags } }
    /// The session each strip went to.
    var sessions: [Int] { state.withLock { $0.sessions } }
    var inside: Int { state.withLock { $0.unanswered.count } }
    var mostInside: Int { state.withLock { $0.mostInside } }

    /// The next sessions cannot be made, with these errors.
    func refuse(_ statuses: OSStatus...) { state.withLock { $0.refusals += statuses } }
    /// Sessions go on with any format.
    func acceptAnything() { state.withLock { $0.acceptsAnything = true } }
    /// Answers each strip when it is given; nil keeps it.
    func answer(_ rule: (@Sendable (Given) -> DecodedStrip?)?) { state.withLock { $0.rule = rule } }

    /// Answers for the strip that has waited longest, or for number `index`
    /// of those that wait.
    func finish(_ index: Int = 0, _ result: ((Given) -> DecodedStrip)? = nil) {
        let given = state.withLock { $0.unanswered.remove(at: index) }
        given.done(result?(given) ?? Self.pixels(given))
    }

    func finishAll(_ result: ((Given) -> DecodedStrip)? = nil) {
        while inside > 0 { finish(0, result) }
    }

    /// Pixels of the right size.
    static func pixels(_ given: Given) -> DecodedStrip {
        pixels(width: given.width, height: given.height)
    }

    static func pixels(width: Int, height: Int) -> DecodedStrip {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, StripEncoder.fullRange, nil, &made)
        return made.map(DecodedStrip.pixels) ?? .failed(-1)
    }

    var maker: DecoderMaker {
        { format in
            let height = Int(CMVideoFormatDescriptionGetDimensions(format).height)
            let number = self.state.withLock { state -> Int? in
                if !state.refusals.isEmpty { return nil }
                state.opened.append(height)
                return state.opened.count - 1
            }
            guard let number else {
                return .failure(DecoderError(status: self.state.withLock { $0.refusals.removeFirst() }))
            }
            return .success(Session(self, number))
        }
    }

    private final class Session: DecoderSession {
        let decoder: ScriptedDecoder
        let number: Int
        init(_ decoder: ScriptedDecoder, _ number: Int) {
            self.decoder = decoder
            self.number = number
        }
        func accepts(_ format: CMVideoFormatDescription) -> Bool {
            let height = Int(CMVideoFormatDescriptionGetDimensions(format).height)
            return decoder.state.withLock { $0.acceptsAnything || $0.opened[number] == height }
        }
        func decode(_ sample: CMSampleBuffer, done: @escaping @Sendable (DecodedStrip) -> Void) {
            var head = [UInt8](repeating: 0, count: 11)
            if let block = CMSampleBufferGetDataBuffer(sample) {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: min(head.count, CMBlockBufferGetDataLength(block)),
                                           destination: &head)
            }
            let size = CMSampleBufferGetFormatDescription(sample).map(CMVideoFormatDescriptionGetDimensions)
            let mark = head[7...].reduce(0) { $0 << 8 | Int($1) }
            var tail = [UInt8](repeating: 0, count: 4)
            if let block = CMSampleBufferGetDataBuffer(sample), CMBlockBufferGetDataLength(block) >= tail.count {
                CMBlockBufferCopyDataBytes(block, atOffset: CMBlockBufferGetDataLength(block) - tail.count,
                                           dataLength: tail.count, destination: &tail)
            }
            let given = Given(session: number, tag: head[6], mark: mark, wovenMark: Film.index(tail), isKey: (16...23).contains(head[4] >> 1),
                              width: Int(size?.width ?? 0),
                              height: Int(size?.height ?? 0), done: done)
            let rule = decoder.state.withLock { state in
                state.tags.append(given.tag)
                state.sessions.append(given.session)
                return state.rule
            }
            if let answer = rule?(given) { return done(answer) }
            decoder.state.withLock { state in
                state.unanswered.append(given)
                state.mostInside = max(state.mostInside, state.unanswered.count)
            }
        }
        func end() { decoder.state.withLock { $0.ended.append(number) } }
    }
}

/// A strip decoder with a clock the test sets and a list of what it told.
final class StripRun: Sendable {
    final class Record: Sendable {
        let time = Mutex<UInt64>(1_000_000_000)
        let events = Mutex<[StripDecoder.Event]>([])
    }

    let script = ScriptedDecoder()
    let record = Record()
    let decoder: StripDecoder

    /// With the scripted decoder unless `make` is another. The picture is 128
    /// by 128 unless said otherwise.
    init(width: Int = 128, height: Int = 128, limits: ARDLimits = .standard, make: DecoderMaker? = nil) {
        let record = record
        decoder = StripDecoder(
            size: RemotePixelSize(width: width, height: height), limits: limits,
            clock: { record.time.withLock { $0 } }, make: make ?? script.maker,
            tell: { event in record.events.withLock { $0.append(event) } }
        )
    }

    // MARK: Giving

    /// The next strips of picture `picture` (its time stamp), at these
    /// places, by default a whole one. A strip's tag is picture and place, so
    /// that the script can be asked which strips it was given. `key`: the
    /// first of them is a key picture, and as a Mac does it each of them has
    /// `sets` in front. `settles`: waits until the decoder has done with them
    /// what it can.
    func send(_ picture: Int, _ places: [Int] = [0, 1, 2, 3], key: Bool = false,
              sets: [[UInt8]] = CarriedStrips.small.sets, padding: Int = 0, settles: Bool = true) {
        // In one go: what comes of the first strip is heard behind the last,
        // however busy the machine is.
        decoder.queue.sync {
            for (index, place) in places.enumerated() {
                let isKey = key && index == 0
                let unit = [isKey ? 0x28 : 0x02, 1, Self.tag(picture, place)] + [UInt8](repeating: 0, count: padding)
                decoder.decode(StripDecoder.Strip(
                    units: (key ? sets : []) + [unit], place: place, timeStamp: UInt32(picture),
                    arrival: UInt64(picture * 10 + place)
                ))
            }
        }
        if settles { settle() }
    }

    /// The Mac left these out of the picture that was given last.
    func leaveOut(_ picture: Int, _ places: [Int]) {
        decoder.leaveOut(places, of: UInt32(picture))
        settle()
    }

    /// Begins again after 64 pictures.
    static func tag(_ picture: Int, _ place: Int) -> UInt8 { UInt8(truncatingIfNeeded: picture * 4 + place) }

    /// The script answers every strip at once, until told otherwise.
    func answerAtOnce(_ result: @escaping @Sendable (ScriptedDecoder.Given) -> DecodedStrip = ScriptedDecoder.pixels) {
        script.answer { result($0) }
    }

    func pass(milliseconds: UInt64) {
        settle()
        record.time.withLock { $0 += milliseconds * 1_000_000 }
    }

    /// Until everything that can happen has. What one strip sets off goes
    /// from the one queue to the other and back a few times.
    func settle() {
        for _ in 0..<200 {
            decoder.queue.sync {}
            decoder.lane.queue.sync {}
        }
    }

    // MARK: What was told

    var events: [StripDecoder.Event] {
        settle()
        return record.events.withLock { $0 }
    }

    /// Everything told, in short words: `picture 3`, `key decoder(-12909)`,
    /// `failed unavailable`.
    var told: [String] { events.map(Self.words(for:)) }

    static func words(for event: StripDecoder.Event) -> String {
        switch event {
        case .picture(let picture): "picture \(picture.timeStamp)"
        case .needsKeyPicture(let trouble, _): "key \(trouble)"
        case .failed(let failure): "failed \(failure)"
        }
    }

    var pictures: [RemoteVideoPicture] {
        events.compactMap { if case .picture(let picture) = $0 { picture } else { nil } }
    }

    func forget() {
        settle()
        record.events.withLock { $0 = [] }
    }
}
