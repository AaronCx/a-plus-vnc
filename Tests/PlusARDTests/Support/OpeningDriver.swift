import Foundation
import RemoteCore
@testable import PlusARD
@testable import PlusRFB

/// Plays the link's part for an opening, without a link: feeds it what a
/// Mac sends, in the pieces given, answers its credential request, runs its
/// computation at once, and writes down everything it asks for.
final class OpeningDriver {
    enum Written: Equatable {
        case bytes([UInt8])
        case alone([UInt8])
    }

    let opening: any ConnectionOpening
    var credential: RemoteCredential?
    private(set) var written: [Written] = []
    private(set) var events: [BackendEvent] = []
    private(set) var asked = 0
    private(set) var computed = 0
    private(set) var failure: RFBFailure?
    private(set) var result: OpeningResult?
    /// Bytes of the last piece the opening left to the session.
    private(set) var rest: [UInt8] = []
    /// Stops before the computation runs, so that a test can end the stream
    /// there.
    var holdsComputation = false
    private(set) var heldJob: (any OpeningComputation)?
    /// The computation's last result, for a test of what the opening wipes.
    private(set) var lastResult: (any OpeningComputationResult)?
    /// The last credential handed to the opening, likewise.
    private(set) var lastCredential: CredentialBytes?

    init(_ opening: any ConnectionOpening, credential: RemoteCredential? = .usernamePassword(username: "ann",
                                                                                              password: "xyz")) {
        self.opening = opening
        self.credential = credential
    }

    /// Everything we wrote, joined.
    var sentBytes: [UInt8] {
        written.flatMap { written -> [UInt8] in
            switch written {
            case .bytes(let bytes), .alone(let bytes): return bytes
            }
        }
    }

    var isOver: Bool { failure != nil || result != nil }

    /// Feeds `bytes` in pieces of `size` bytes (all at once for 0).
    func feed(_ bytes: [UInt8], pieces size: Int = 0) {
        let step = size > 0 ? size : max(1, bytes.count)
        var at = 0
        while at < bytes.count, !isOver {
            let piece = Array(bytes[at..<min(bytes.count, at + step)])
            at += piece.count
            give(piece)
        }
    }

    private func give(_ piece: [UInt8]) {
        guard !isOver else { return }
        carryOut(opening.consume(Data(piece)), piece: piece)
    }

    private func carryOut(_ outcome: Result<[OpeningAction], RFBFailure>, piece: [UInt8]?) {
        let actions: [OpeningAction]
        switch outcome {
        case .failure(let failure):
            self.failure = failure
            return
        case .success(let list):
            actions = list
        }
        for action in actions {
            switch action {
            case .send(let bytes):
                written.append(.bytes(bytes))
            case .sendAlone(let bytes):
                written.append(.alone(bytes))
            case .event(let event):
                events.append(event)
            case .fail(let failure):
                self.failure = failure
                return
            case .askCredential(_, let used):
                asked += 1
                let left = piece.map { Array($0[used...]) } ?? []
                let bytes = credential.map { CredentialBytes($0) }
                lastCredential = bytes
                carryOut(opening.credentialArrived(bytes), piece: nil)
                if !left.isEmpty { give(left) }
                return
            case .compute(let job, let used):
                computed += 1
                let left = piece.map { Array($0[used...]) } ?? []
                if holdsComputation {
                    heldJob = job
                    return
                }
                switch job.run(shouldStop: { false }) {
                case .failure(let failure):
                    self.failure = failure
                    return
                case .success(let done?):
                    lastResult = done
                    carryOut(opening.computed(done), piece: nil)
                case .success(nil):
                    self.failure = .internalError
                    return
                }
                if !left.isEmpty { give(left) }
                return
            case .finished(let result, let used):
                self.result = result
                rest = piece.map { Array($0[used...]) } ?? []
                return
            }
        }
    }

    /// What the opening says when the stream ends now.
    func streamEnds() {
        failure = opening.streamEnded()
    }

    /// What the opening says when its step has waited too long.
    func timeIsUp() {
        failure = opening.timeIsUp()
    }

    var ardFailure: ARDFailure? { failure.flatMap { ARDFailure($0) } }
}
