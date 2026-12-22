import Foundation
import PlusRFB
import RemoteCore

/// Everything that can end an attempt of PlusARD's, with how far its login
/// had got (docs/protocol/ard.md 29.2; design rows of the attempt table).
/// Reported to the link as `RFBFailure.host`, and read back by the attempt
/// policy, which decides by `kind` and `progress` what comes next.
///
/// Nothing here carries bytes of the stream or anything of a credential:
/// a `detail` holds numbers and names of fields, and a reason from the Mac
/// is cleaned and cut by whoever read it.
struct ARDFailure: HostFailureReason, Equatable {
    enum Kind: Equatable {
        /// The greeting is not `RFB 003.889` (4.1).
        case notAMac
        /// The list of login types is empty, with the Mac's reason (4.2).
        case emptyList(reason: String?)
        /// The list has no type 33; what it offered (4.5).
        case noSRP(offered: [UInt8])
        /// The Mac closed after the type byte and the key request, before
        /// any of its key reply (5.2 item 4).
        case closedAfterKeyRequest
        /// Something these notes do not describe (29.1 rule 3), with the
        /// field and the numbers that did not fit.
        case mismatch(String)
        /// No whole answer in the time of row 87.
        case silence
        /// In place of the challenge: an empty frame, 1 to 5, or a close
        /// (5.9).
        case accountNotAccepted
        /// More rounds than row 12 allows.
        case tooMuchWork(rounds: UInt64)
        /// After our proof: an empty frame, 1 to 5, or a close (5.9).
        case refused
        /// The Mac's proof is wrong, not 64 bytes, or missing (5.9).
        case wrongProof
        /// The Mac's proof was right and SecurityResult was not 0, with its
        /// reason if one came in time (29.2 step 6).
        case securityResult(status: UInt32, reason: String?)
        /// No answer from the owner.
        case credentialMissing
        /// A password came without a name.
        case credentialWrongKind
        /// A name or a password outside rows 75 and 76.
        case credentialUnusable
        /// ServerInit outside the limits (rfb.md 19 rows 2 and 5).
        case serverInit(String)
        /// The clear phase after ServerInit broke a rule of 3.3 or row 15,
        /// or no key change came in time (row 16).
        case clearPhase(String)
        /// A record broke 9.4: its size, its digest or its content size,
        /// with the counter it was read under.
        case badRecord(String, counter: UInt32)
        /// A record after the counter's last (row 20).
        case counterLimit
        /// A second key change, with its number (8.2, row 21).
        case secondKeyChange(number: UInt32)
        /// No picture within row 81's time of the first request.
        case noPicture
        /// The Standard session ended for a reason of ard.md 10 to 18: a
        /// limit, rectangles it cannot read, the watchdog (design 4.12).
        case session(String)
        /// Video was on the screen, ended for this reason, and no rectangle
        /// came in its place (29.5, row 95).
        case videoEnded(RemoteSessionMode.VideoFailure)
        /// The owner asked for a display that is upright where the one there
        /// is lies, or the other way round: a new connection (18.5).
        case displayTurns
        /// The system refused a step of the cryptography: the RSA key, the
        /// stretching, a cipher. Never the host's bytes.
        case system(String)
    }

    var kind: Kind
    var progress: LoginProgress

    init(_ kind: Kind, _ progress: LoginProgress) {
        self.kind = kind
        self.progress = progress
    }

    /// The failure as the link carries it.
    var rfb: RFBFailure { .host(HostFailure(self)) }

    /// The failure an `RFBFailure` carries, when it is one of PlusARD's.
    init?(_ failure: RFBFailure) {
        guard case .host(let host) = failure, let own = host.reason as? ARDFailure else { return nil }
        self = own
    }

    // MARK: HostFailureReason

    /// Authentication only when the name or the password is what is wrong,
    /// so that an owner never retries those as they are.
    var category: RemoteBackendError.Category {
        switch kind {
        case .accountNotAccepted, .refused, .securityResult, .credentialMissing, .credentialWrongKind,
             .credentialUnusable:
            return .authentication
        case .notAMac, .emptyList, .noSRP, .closedAfterKeyRequest, .mismatch, .silence, .tooMuchWork,
             .wrongProof, .serverInit, .clearPhase, .badRecord, .counterLimit, .secondKeyChange, .noPicture,
             .session, .videoEnded, .displayTurns, .system:
            return .connection
        }
    }

    func message(host: String, port: Int) -> String {
        switch kind {
        case .notAMac:
            return "This computer did not answer as a Mac does. Nothing was sent."
        case .emptyList(let reason):
            guard let reason = Self.usable(reason) else { return "The Mac refused the connection." }
            return "The Mac refused the connection: \(reason)"
        case .noSRP(let offered):
            if offered.contains(ARDNumbers.LoginType.vncPassword),
               !offered.contains(ARDNumbers.LoginType.accountLogin), !offered.contains(ARDNumbers.LoginType.none) {
                return "This Mac offers no sign-in this app can use for a Mac. "
                    + "Add it as another computer with its VNC password."
            }
            return "This Mac offers no sign-in this app can use for a Mac."
        case .closedAfterKeyRequest, .mismatch:
            if progress >= .proofSent { return "This Mac's answer was not understood." }
            return "This Mac answered in a way this app does not understand."
        case .silence:
            return "This Mac did not answer."
        case .accountNotAccepted:
            return "The Mac did not accept this account."
        case .tooMuchWork:
            return "This Mac asks for more work than this app does for a sign-in."
        case .refused:
            return "The Mac refused the name or the password."
        case .wrongProof:
            return "This computer could not prove that it knows the account."
        case .securityResult(_, let reason):
            guard let reason = Self.usable(reason) else { return "The Mac refused the sign-in." }
            return "The Mac refused the sign-in: \(reason)"
        case .credentialMissing:
            return "This Mac asks for an account name and a password, and they are not both saved for it."
        case .credentialWrongKind:
            return "This Mac asks for an account name as well as a password."
        case .credentialUnusable:
            return "The account name or the password cannot be used with this sign-in: "
                + "the name may be at most 234 bytes, the password at most 1,024."
        case .serverInit, .clearPhase:
            return "This Mac's encrypted session could not be started."
        case .badRecord, .counterLimit, .secondKeyChange, .noPicture, .session, .videoEnded, .displayTurns:
            return "This Mac's encrypted session could not be kept going."
        case .system:
            return "This device could not carry out the sign-in's encryption."
        }
    }

    func isSame(as other: any HostFailureReason) -> Bool {
        (other as? ARDFailure) == self
    }

    /// Numbers and names only: what an overlay or a log may show.
    var description: String {
        "ARDFailure(\(kind), \(progress))"
    }

    // MARK: Sentences for the attempt policy

    /// Row 1 on a host that has proved itself.
    static let notAMacAnyMore = "This computer did not answer as a Mac does, though it did before. Nothing was sent."
    /// Rows 4 and 5 on a host that has proved itself.
    static let betterSignInBefore = "This Mac offered a better sign-in before and does not now. Nothing was sent."

    /// A reason with something in it, as a sentence.
    private static func usable(_ reason: String?) -> String? {
        guard let reason else { return nil }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return nil }
        return ".!?".contains(last) ? trimmed : trimmed + "."
    }
}
