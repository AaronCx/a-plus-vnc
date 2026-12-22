import Foundation
import PlusRFB

/// The media offer, message 28 (docs/protocol/ard.md 20.3 to 20.5): an
/// identifier, four keys drawn for this offer alone, and the proposals for
/// sound and for one picture stream, which are opaque here. No second
/// picture stream is offered.
///
/// Printing an offer, or taking it apart with `dump`, shows sizes and none
/// of the bytes. `message()` does hold the keys: it goes into a record and
/// nowhere else.
struct MediaOffer {
    /// The option bits (20.4), a number with its high byte first.
    struct Options: OptionSet {
        let rawValue: UInt32
        /// The first picture stream may come at 60 pictures a second.
        static let sixtyPictures = Options(rawValue: 1)
        /// The Mac leaves the pointer out of the picture.
        static let noPointer = Options(rawValue: 4)
    }

    /// The four keys (20.5), each the 46 bytes of 22.1. Up is from us to the
    /// Mac. A `SecretBuffer` prints none of its bytes and wipes them when the
    /// last one who holds it lets go.
    struct Keys {
        let soundUp: SecretBuffer
        let soundDown: SecretBuffer
        let pictureUp: SecretBuffer
        let pictureDown: SecretBuffer
    }

    typealias RandomSource = @Sendable (UnsafeMutableRawBufferPointer) -> Bool

    var version = ARDNumbers.MediaExchange.offerVersion
    var options: Options = [.sixtyPictures, .noPointer]
    let identifier: [UInt8]
    let keys: Keys
    let soundProposal: [UInt8]
    let pictureProposal: [UInt8]

    /// Draws the identifier and the keys. Nil when a proposal is empty or
    /// above row 86's bound, or when `random`, the system's generator unless
    /// a test says otherwise, fails.
    init?(soundProposal: [UInt8], pictureProposal: [UInt8], limits: ARDLimits,
          random: RandomSource = RFBOptions.standard.random) {
        let sizes = 1...limits.mediaProposalBytes
        guard sizes.contains(soundProposal.count), sizes.contains(pictureProposal.count) else { return nil }
        var identifier = [UInt8](repeating: 0, count: ARDNumbers.MediaExchange.identifierBytes)
        guard identifier.withUnsafeMutableBytes({ random($0) }) else { return nil }
        func key() -> SecretBuffer? {
            let key = SecretBuffer(count: ARDNumbers.MediaExchange.keyBytes)
            return random(UnsafeMutableRawBufferPointer(start: key.pointer, count: key.count)) ? key : nil
        }
        guard let soundUp = key(), let soundDown = key(), let pictureUp = key(), let pictureDown = key() else {
            return nil
        }
        self.identifier = identifier
        keys = Keys(soundUp: soundUp, soundDown: soundDown, pictureUp: pictureUp, pictureDown: pictureDown)
        self.soundProposal = soundProposal
        self.pictureProposal = pictureProposal
    }

    /// The whole message (20.3). It fits in one record: row 86 bounds the
    /// proposals.
    ///
    /// It is written once, into room for all of it: an array that grew would
    /// leave the keys behind in the memory it lets go. The array returned is
    /// their only copy, and the caller's to wipe (`Digest.wipe`) once it is
    /// in its record.
    func message() -> [UInt8] {
        let head = ARDNumbers.MediaExchange.offerHeadBytes
        let count = head + identifier.count + 4 * ARDNumbers.MediaExchange.keyBytes + soundProposal.count
            + pictureProposal.count
        var message: [UInt8] = []
        message.reserveCapacity(count)
        message += [ARDNumbers.Message.media, 0]
        // Everything behind this field, which ends at 4.
        ARDNumbers.append(UInt16(clamping: count - 4), to: &message)
        ARDNumbers.append(version, to: &message)
        ARDNumbers.append(options.rawValue, to: &message)
        ARDNumbers.append(UInt16(clamping: soundProposal.count), to: &message)
        ARDNumbers.append(UInt16(clamping: pictureProposal.count), to: &message)
        // No second picture stream, and four bytes that were always 0.
        ARDNumbers.append(UInt16(0), to: &message)
        ARDNumbers.append(UInt32(0), to: &message)
        message += identifier
        message += keys.soundUp.raw
        message += keys.soundDown.raw
        message += soundProposal
        message += keys.pictureUp.raw
        message += keys.pictureDown.raw
        message += pictureProposal
        return message
    }
}

// The identifier and the proposals name a session: they reach no log and no
// failed assertion either, and `dump` finds no parts to list.
extension MediaOffer: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "media offer, version \(version), options \(options.rawValue), sound \(soundProposal.count) bytes, "
            + "picture \(pictureProposal.count) bytes"
    }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
