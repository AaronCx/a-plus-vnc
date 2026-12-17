import Foundation

/// How to reach one Mac with PlusARD, and what this app has learnt about
/// it. A value: the owner keeps it with the host.
public struct PlusARDConfiguration: Sendable, Equatable {
    /// How many pixels a Retina Mac is asked for.
    public enum Quality: String, Sendable, Equatable, CaseIterable {
        /// Every pixel: no host scale.
        case sharp
        /// Half the size on a Retina Mac.
        case balanced
        /// The same as `balanced` for now; the place for a lossy encoding
        /// later.
        case fast
    }

    /// What of the two clipboards travels.
    public enum Clipboard: String, Sendable, Equatable, CaseIterable {
        /// Nothing of either clipboard.
        case off
        /// The Mac's text arrives; the phone's is never sent.
        case fromMac
    }

    /// A per-host pin of the kind of session.
    public enum Mode: String, Sendable, Equatable, CaseIterable {
        /// Standard, then the basic session, then the end card.
        case automatic
        /// Standard only.
        case standard
        /// The basic encrypted session only.
        case standardBasic
        /// Plain VNC, not encrypted, type 30 allowed: the person's choice,
        /// and the only way type 30 reaches a Mac that has proved itself.
        case vnc
    }

    /// When plain VNC may start by itself.
    public enum UnencryptedFallback: String, Sendable, Equatable, CaseIterable {
        /// Only on a Mac that has never proved itself, before our proof has
        /// gone out.
        case ifNeverProved
        /// Never: every step down is the person's choice.
        case never
    }

    /// What this app has learnt about one Mac, for the owner to keep with
    /// the host. It holds no secret.
    public struct HostRecord: Sendable, Equatable, Codable {
        /// A login of type 33 with a right proof of the Mac's has happened.
        public var hasProvedAccount: Bool
        /// SHA-256 of the Mac's RSA key, saved after such a proof.
        public var publicKeyDigest: [UInt8]?

        public init(hasProvedAccount: Bool = false, publicKeyDigest: [UInt8]? = nil) {
            self.hasProvedAccount = hasProvedAccount
            self.publicKeyDigest = publicKeyDigest
        }
    }

    public var host: String
    public var port: Int
    public var quality: Quality
    public var clipboard: Clipboard
    public var mode: Mode
    public var hostRecord: HostRecord
    public var unencryptedFallback: UnencryptedFallback

    public init(host: String, port: Int = 5900, quality: Quality = .balanced, clipboard: Clipboard = .off,
                mode: Mode = .automatic, hostRecord: HostRecord = HostRecord(),
                unencryptedFallback: UnencryptedFallback = .ifNeverProved) {
        self.host = host
        self.port = port
        self.quality = quality
        self.clipboard = clipboard
        self.mode = mode
        self.hostRecord = hostRecord
        self.unencryptedFallback = unencryptedFallback
    }
}
