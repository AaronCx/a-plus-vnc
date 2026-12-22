import Foundation
import RemoteCore

/// Everything of a connection before its session: from the host's first
/// byte to ServerInit. The link gives it what the host sends and carries out
/// what it asks for; it never touches the stream itself.
///
/// PlusRFB's own is `PlainOpening`, the RFB handshake. Another protocol may
/// bring one of its own, with arithmetic that runs off the reading and steps
/// that each wait no longer than their own limit.
///
/// Confined to the link's queue. Every call answers with the actions to
/// carry out, in order, or with the failure that ends the connection; a
/// call that fails has failed for good, and every later call fails the same
/// way. The answers are `Result`s, not typed throws, so that the requirements
/// stay plain for every toolchain that builds the package.
package protocol ConnectionOpening: AnyObject {
    /// The next piece of what the host sent.
    func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure>
    /// The owner's answer to `.askCredential`, or nil when there is none.
    /// The opening wipes the buffers, or hands them on to a computation
    /// that does.
    func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure>
    /// What a `.compute` came to.
    func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure>
    /// What it means that the host closed or reset the stream here.
    func streamEnded() -> RFBFailure
    /// The stream broke here, and not by the host's doing: what the host had
    /// already begun to say against us, or nil when it had said nothing, and
    /// then the failure is the network's (rfb.md 3.12, ard.md 29.2).
    func streamBroke() -> RFBFailure?
    /// What it means that the step in hand waited longer than `waitLimit`.
    func timeIsUp() -> RFBFailure
    /// Where the opening is, in the words a person is told when the host
    /// goes quiet or closes there.
    var awaiting: RFBFailure.Step { get }
    /// Nanoseconds the step in hand may wait for the host, from the moment
    /// the opening last sent something or was last given an answer or a
    /// result. Nil: only the handshake's overall limit (rfb.md 19, row 34).
    var waitLimit: UInt64? { get }
    /// The link is closing, for the owner or for a failure: every secret
    /// the opening holds is wiped now, not when the link lets go of it.
    func cancel()
}

extension ConnectionOpening {
    /// For an opening that reads no refusal piece by piece.
    package func streamBroke() -> RFBFailure? { nil }
}

/// What an opening asks the link to do.
package enum OpeningAction {
    /// Write these bytes, after everything written before.
    case send([UInt8])
    /// Write these bytes after everything written before, in a piece of
    /// their own: nothing else goes to the stream in the same `send`.
    case sendAlone([UInt8])
    /// Ask the owner for a credential of this form. `used` bytes of the
    /// piece were taken; the rest waits for the answer. Comes only from
    /// `consume`.
    case askCredential(RemoteCredentialRequest.Form, used: Int)
    /// Arithmetic that may take long: the link runs it with the owner's stop
    /// flag, its time not counted against the host, and gives the result to
    /// `computed` in a turn of its own. `used` counts as for
    /// `askCredential` when it comes from `consume`. Always the last action
    /// of a list.
    case compute(any OpeningComputation, used: Int)
    /// An event for the owner, posted at once, before anything that ends
    /// the same connection.
    case event(BackendEvent)
    /// The opening is over. `used` bytes of the piece were taken; the rest
    /// belongs to the session. Comes only from `consume`.
    case finished(OpeningResult, used: Int)
    /// The opening has failed for good: the actions before it are carried
    /// out first, so that an event in front of it (a host's proof) reaches
    /// the owner before the end of the connection it came on.
    case fail(RFBFailure)
}

/// Work an opening hands the link, run on the link's login queue, off the
/// link's own, while the link goes on taking the stream's events.
package protocol OpeningComputation: Sendable {
    /// The result, or a failure; nil when `shouldStop` said so. Lets go of
    /// whatever secret the computation holds on every path. `shouldStop`
    /// turns true when the owner or the link closes the connection.
    func run(shouldStop: @escaping @Sendable () -> Bool) -> Result<(any OpeningComputationResult)?, RFBFailure>
}

/// What an `OpeningComputation` came to. Only the opening that asked for it
/// knows its type.
package protocol OpeningComputationResult: Sendable {
    /// Lets go of every secret the result holds. Called on a result that
    /// arrives after its connection has ended, which nobody reads.
    func wipe()
}

extension OpeningComputationResult {
    /// A result that holds no secret has nothing to let go of.
    package func wipe() {}
}

/// What the session begins with.
package struct OpeningResult {
    package var serverInit: ServerInit
    /// Nil: plain RFB from here on. Otherwise every later byte, both ways,
    /// is in this layer's records, from the byte after the opening's last.
    package var records: (any RecordLayer)? = nil
    /// What the opening announced in SetEncodings, if it sent one; nil:
    /// the session's own list.
    package var listedEncodings: [Int32]? = nil

    package init(serverInit: ServerInit, records: (any RecordLayer)? = nil, listedEncodings: [Int32]? = nil) {
        self.serverInit = serverInit
        self.records = records
        self.listedEncodings = listedEncodings
    }
}

/// A layer that wraps every message of the session in records of its own:
/// the host's bytes are opened record by record, and every message the
/// client sends is sealed in a record of its own, in the order written.
///
/// Confined to the link's queue. A record is opened only once the one
/// before it has been framed, so that whatever the framer finds in record k
/// is acted on before record k + 1 is read.
package protocol RecordLayer: AnyObject {
    /// Received bytes, cut anywhere.
    func append(_ bytes: ChunkSlice)
    /// The next record's content as a chunk of its own on `ledger`; nil
    /// until all of it is here. A failure ends the connection.
    func nextRecord(ledger: ChunkLedger) -> Result<Chunk?, RFBFailure>
    /// One message, one record, ready for the stream. Nil when the message
    /// is longer than one record can hold. Whatever it writes the message
    /// into on the way is wiped (docs/protocol/ard.md 29.5).
    func seal(_ message: [UInt8]) -> [UInt8]?
    /// Received bytes that wait for the rest of their record.
    var bufferedBytes: Int { get }
}

extension RecordLayer {
    /// The same for a message that holds secrets, which is wiped behind it.
    func seal(_ message: SecretBytes) -> [UInt8]? {
        defer { message.wipe() }
        return message.withArray { seal($0) }
    }
}
