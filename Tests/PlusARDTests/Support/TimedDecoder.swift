import Foundation
import RemoteCore
import VideoToolbox
@testable import PlusARD

/// The real `StripDecoder` on a clock that a test moves, and behind it a decoder
/// that takes its time: for what a phone under load does with a burst.
///
/// The decoder has up to eight strips inside at a time and gives them back in
/// their order. It refuses a strip whose predecessor it has not decoded, as the
/// system's does (docs/protocol/ard.md 25.5). A strip that the Mac left out is
/// nobody's predecessor.
final class TimedDecoder {
    /// From a strip's way in to its way out at the least, and from one way out
    /// to the next.
    private let strip: UInt64
    private let pace: UInt64

    private let run: StripRun
    /// When those inside are done, in their order.
    private var ends: [UInt64] = []
    private var lastEnd: UInt64 = 0
    /// The last strip it decoded, by its place in the film; nil behind one that
    /// it could not.
    private var last: Int?
    /// By a strip's place in the film: the one it was made from.
    private var needed: [Int: Int] = [:]
    /// In place of its own rule, which is for films whose heads say nothing.
    var answer: ((ScriptedDecoder.Given) -> DecodedStrip)?

    init(strip: UInt64) {
        let limits = ARDLimits.standard
        (self.strip, pace) = (strip, strip / UInt64(limits.stripsInDecoder))
        run = StripRun(limits: limits)
        run.script.acceptAnything()
    }

    /// When the next one is done.
    var next: UInt64? { ends.first }

    func expect(_ size: RemotePixelSize) { run.decoder.expect(size: size) }

    /// What the decoder says at once.
    func decode(_ strip: StripDecoder.Strip, _ index: Int, needs before: Int? = nil, at now: UInt64) -> [StripDecoder.Event] {
        needed[index] = before
        run.record.time.withLock { $0 = now }
        run.decoder.decode(strip)
        return settle(at: now)
    }

    func leaveOut(_ places: [Int], of timeStamp: UInt32, at now: UInt64) -> [StripDecoder.Event] {
        run.record.time.withLock { $0 = now }
        run.decoder.leaveOut(places, of: timeStamp)
        return settle(at: now)
    }

    /// The next strip is done.
    func finish() -> [StripDecoder.Event] {
        let now = ends.removeFirst()
        run.record.time.withLock { $0 = now }
        run.script.finish(0) { [self] given in
            if let answer { return answer(given) }
            let isSound = given.isKey || last.map { $0 == needed[given.mark] } == true
            last = isSound ? given.mark : nil
            return isSound ? ScriptedDecoder.pixels(given) : .failed(kVTVideoDecoderBadDataErr)
        }
        return settle(at: now)
    }

    private func settle(at now: UInt64) -> [StripDecoder.Event] {
        for _ in 0..<3 {
            run.decoder.queue.sync {}
            run.decoder.lane.queue.sync {}
        }
        run.decoder.queue.sync {}
        while ends.count < run.script.inside {
            lastEnd = max(now + strip, lastEnd + pace)
            ends.append(lastEnd)
        }
        return run.record.events.withLock { events in
            defer { events = [] }
            return events
        }
    }
}
