import Foundation
@testable import PlusARD
@testable import PlusRFB

/// The waits of a test against the fake Mac. The fake computes its side of
/// the login inside the client's `send`, so its arithmetic counts as the
/// time the Mac takes to answer, and an unoptimised, instrumented or busy
/// run needs many times what a fast one does. A test whose Mac answers
/// therefore never comes near a limit, and one whose Mac stays silent
/// shortens the one wait that the silence runs into, and no other.
extension ARDLimits {
    /// Every wait for the Mac, 10 minutes: longer than a test may take.
    static var patient: ARDLimits {
        var limits = ARDLimits.standard
        for wait in waits { limits[keyPath: wait] = 600_000_000_000 }
        return limits
    }

    /// `patient`, with `wait` short.
    static func impatient(_ wait: WritableKeyPath<ARDLimits, UInt64>) -> ARDLimits {
        var limits = patient
        limits[keyPath: wait] = 100_000_000
        return limits
    }

    /// The limits for a Mac with this fault: the wait in which the fault
    /// leaves the client without an answer is short.
    static func suited(to fault: FakeMac.Fault) -> ARDLimits {
        switch fault {
        case .silentKeyReply: return impatient(\.answerWait)
        case .silentAfterProof: return impatient(\.proofAnswerWait)
        case .noKeyChange: return impatient(\.keyChangeWait)
        case .noPicture: return impatient(\.firstPictureWait)
        default: return patient
        }
    }

    private static var waits: [WritableKeyPath<ARDLimits, UInt64>] {
        [\.answerWait, \.proofAnswerWait, \.keyChangeWait, \.firstPictureWait, \.firstLayoutWait,
         \.displayAnswerWait, \.displayRequestWait, \.armWatchdog, \.mediaAnswerWait, \.firstMediaPacketWait,
         \.mediaSilenceWait, \.pictureSilenceWait, \.keyPictureWait, \.firstVideoPictureWait, \.noPictureWait,
         \.undecodedWait, \.undecodedFirstWait, \.networkGapWait, \.lull, \.clientWordSpacing, \.displayWakeWait,
         \.soundAge]
    }
}

extension RFBOptions {
    /// The options of a test against the fake Mac: 10 minutes for the
    /// handshake as a whole, no rest after a session, and next to no wait
    /// before a Mac that closed before it answered is tried again, four
    /// times as always.
    static var patient: RFBOptions {
        var options = RFBOptions.standard
        options.limits.handshakeSeconds = 600
        options.limits.greetingWaits = [1, 1, 1, 1]
        options.limits.macRestMilliseconds = 0
        return options
    }
}
