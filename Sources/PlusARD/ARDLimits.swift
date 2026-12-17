import Foundation

/// The bounds PlusARD sets on what a Mac sends and on what it sends itself:
/// the rows of docs/protocol/ard.md, section 32, that stages A1 and the
/// basic session reach, each with its row. The rows of rfb.md 19 that
/// ard.md 32 keeps hold through PlusRFB's `RFBLimits`.
///
/// `package` and a value, so that a test can lower a bound or, for the
/// small group of the vectors, trust another prime.
package struct ARDLimits: Sendable, Equatable {
    /// Row 2: the first field of the key reply.
    var keyReplyField: ClosedRange<Int> = 8...2_048
    /// Row 4: the RSA key the system accepts, in bits.
    var rsaKeyBits: ClosedRange<Int> = 2_048...4_096
    /// Row 5: the first field of a login frame.
    var loginFrameField: ClosedRange<Int> = 6...4_096
    /// Row 8: the one prime trusted, compared over all its bytes (5.6).
    var trustedPrime: [UInt8] = ARDNumbers.prime
    /// Row 9: g's block.
    var generatorBytes: ClosedRange<Int> = 1...512
    /// Row 10: the salt.
    var saltBytes: ClosedRange<Int> = 16...255
    /// Row 11: B's block; its value lies above 1 and below N less 1.
    var publicValueBytes: ClosedRange<Int> = 1...512
    /// Row 12: the rounds of the stretching.
    var rounds: ClosedRange<UInt64> = 1...5_000_000
    /// Row 13: the option text.
    var optionTextBytes = 1_024
    /// Row 15: status notices in the clear before the key change, and the
    /// bytes behind each one's length field.
    var clearNotices = 16
    var clearNoticeBytes = 256
    /// Row 17: a record's size, a multiple of 16.
    var recordSizes: ClosedRange<Int> = 32...65_520
    /// Row 20: the last counter a record is read under.
    var recordCounterMaximum: UInt32 = .max
    /// Row 75: the account name, in UTF-8 bytes, with no zero byte.
    var nameBytes: ClosedRange<Int> = 1...234
    /// Row 76: the password, in UTF-8 bytes, with no zero byte.
    var passwordBytes: ClosedRange<Int> = 1...1_024
    /// Row 77: the content of one of our records.
    var recordContentMaximum = 65_498
    /// Row 87: waiting for the key reply, and for the challenge.
    var answerWait: UInt64 = 5_000_000_000
    /// Row 87: waiting for what follows our proof, and for SecurityResult.
    var proofAnswerWait: UInt64 = 10_000_000_000
    /// Section 29.2, step 6: waiting for the reason behind a SecurityResult
    /// that says no.
    var reasonWait: UInt64 = 2_000_000_000
    /// Row 16: from our last clear byte to the whole key change.
    var keyChangeWait: UInt64 = 10_000_000_000
    /// Row 81: from the first request to the first picture.
    var firstPictureWait: UInt64 = 10_000_000_000
    /// Section 5.7: draws of a before one gives an A that does not begin
    /// with a zero byte.
    var secretDraws = 64
    /// Row 39: an unknown message that begins a record of at most this many
    /// bytes is skipped with its record (10.3 rule 1) ...
    var unknownMessageRecordBytes = 4_096
    /// ... and at most this many in a session (10.3 rule 4).
    var skippedMessages = 16
    /// Row 37: what a status notice's length can say; its first 4 bytes are
    /// kept.
    var noticeLengthMaximum = 65_535

    package static let standard = ARDLimits()
}
