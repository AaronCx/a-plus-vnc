import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

/// Whether this device can decode High Performance video: the only place that
/// answers that (docs/protocol/ard.md 25.2).
///
/// No call of the system's answers it. `VTIsHardwareDecodeSupported` knows
/// the codec and not the kind of colour, and says yes on devices that may
/// not do 4:4:4. So one picture that the package carries is decoded in the
/// way a Mac's strips are, and a few of its pixels are looked at.
final class DecoderProbe: Sendable {
    enum Answer: Sendable, Equatable {
        case yes
        /// This device cannot, with the system's error, or 0 when a picture
        /// came out that was not the one that went in.
        case no(OSStatus)
        /// Not known, because something else went wrong: with the system's
        /// error, or 0 when there was none, also when the decoder did not
        /// answer in time. Ask again before the next session.
        case notNow(OSStatus)

        /// Whether it holds for the life of the app. An error that may pass
        /// would otherwise keep video away until the app is started again.
        /// "No decoder found" is one of them: a device without the hardware
        /// says so, and perhaps one whose hardware is busy as well.
        fileprivate var isKept: Bool {
            switch self {
            case .yes: true
            case .no(let status): status != kVTCouldNotFindVideoDecoderErr
            case .notNow: false
            }
        }
    }

    /// The one for the life of the app.
    static let shared = DecoderProbe()

    private struct State {
        /// The one that is kept.
        var answer: Answer?
        /// Who asked while the picture was being decoded.
        var asking: [@Sendable (Answer) -> Void] = []
        /// How often the picture was given to a decoder. Only the last try
        /// can answer.
        var tries = 0
        /// Where the last try is, until it comes back. When it never does,
        /// the next one goes there too: it gets a new session, and if the
        /// system holds that thread, it holds no second one.
        var lane: DecoderLane?
    }

    private let state = Mutex(State())
    private let make: DecoderMaker
    private let wait: UInt64
    /// Where the answers are told: never the caller's thread, and never the
    /// system's.
    private let queue = DispatchQueue(label: "plusard.probe", qos: .userInitiated)

    /// `wait`: how long a decoder has for the picture, in nanoseconds.
    init(
        make: @escaping DecoderMaker = VideoToolboxSession.hardware,
        wait: UInt64 = ARDLimits.standard.decoderProbeWait
    ) {
        self.make = make
        self.wait = wait
    }

    /// Returns at once and calls `then` once, on a queue of the probe's. The
    /// first call decodes the picture, which takes up to a tenth of a second;
    /// calls during that wait for the same picture, and later ones get the
    /// answer that is known, or a new try if it was none to keep.
    func ask(_ then: @escaping @Sendable (Answer) -> Void) {
        let (known, number) = state.withLock { state -> (Answer?, Int?) in
            if let answer = state.answer { return (answer, nil) }
            state.asking.append(then)
            guard state.asking.count == 1 else { return (nil, nil) }
            state.tries += 1
            return (nil, state.tries)
        }
        if let known {
            queue.async { then(known) }
        } else if let number {
            queue.async { self.decode(number) }
        }
    }

    private func decode(_ number: Int) {
        guard let format = StripFormat(sets: ProbePicture.sets) else { return told(.notNow(noErr), by: number) }
        let lane = state.withLock { state in
            let lane = state.lane ?? DecoderLane(make: make)
            state.lane = lane
            return lane
        }
        lane.decode(DecoderLane.Job(units: ProbePicture.units, format: format, session: number)) { result in
            self.told(Self.answer(to: result), by: number, from: lane)
        }
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { self.told(.notNow(noErr), by: number) }
    }

    private static func answer(to result: DecodedStrip) -> Answer {
        switch result {
        case .pixels(let pixels):
            ProbePicture.isShown(by: pixels) ? .yes : .no(noErr)
        case .failed(let status)
            where status == kVTCouldNotFindVideoDecoderErr || status == kVTVideoDecoderUnsupportedDataFormatErr:
            .no(status)
        case .failed(let status):
            .notNow(status)
        case .withheld, .tooSoon:
            .notNow(noErr)
        }
    }

    /// The answer of one try, or, without a lane, that it has none yet.
    private func told(_ answer: Answer, by number: Int, from lane: DecoderLane? = nil) {
        let asking = state.withLock { state -> [@Sendable (Answer) -> Void] in
            guard number == state.tries else { return [] }
            if answer.isKept { state.answer = answer }
            if let lane {
                lane.end()
                state.lane = nil
            }
            defer { state.asking = [] }
            return state.asking
        }
        queue.async { asking.forEach { $0(answer) } }
    }
}
