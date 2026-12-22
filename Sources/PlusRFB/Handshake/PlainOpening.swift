import Foundation

/// The RFB handshake as a `ConnectionOpening`: one `HandshakeMachine`, its
/// actions passed on as the opening's. It never sends a piece alone, posts
/// no event and has no step limit of its own; its one computation is the
/// account login (rfb.md 15.3).
package final class PlainOpening: ConnectionOpening {
    private var machine: HandshakeMachine
    private let random: AppleDHLogin.RandomSource

    package init(options: RFBOptions) {
        machine = HandshakeMachine(options: options)
        random = options.random
    }

    package func consume(_ piece: Data) -> Result<[OpeningAction], RFBFailure> {
        Result { () throws(RFBFailure) -> [OpeningAction] in
            var actions: [OpeningAction] = []
            for action in try machine.consume(piece) {
                switch action {
                case .send(let message):
                    actions.append(.send(message))
                case .askCredential(let form, let used):
                    actions.append(.askCredential(form, used: used))
                case .finished(let serverInit, let used):
                    actions.append(.finished(OpeningResult(serverInit: serverInit), used: used))
                case .computeLogin(let job):
                    // Follows only an answer of the owner's.
                    job.wipe()
                    throw .internalError
                }
            }
            return actions
        }
    }

    package func credentialArrived(_ credential: CredentialBytes?) -> Result<[OpeningAction], RFBFailure> {
        Result { () throws(RFBFailure) -> [OpeningAction] in
            var actions: [OpeningAction] = []
            for action in try machine.credentialArrived(credential) {
                switch action {
                case .send(let message):
                    actions.append(.send(message))
                case .computeLogin(let job):
                    actions.append(.compute(AccountLoginComputation(job: job, random: random), used: 0))
                case .askCredential, .finished:
                    throw .internalError
                }
            }
            return actions
        }
    }

    package func computed(_ result: any OpeningComputationResult) -> Result<[OpeningAction], RFBFailure> {
        Result { () throws(RFBFailure) -> [OpeningAction] in
            guard let reply = result as? AppleDHLogin.Reply else { throw .internalError }
            var actions: [OpeningAction] = []
            for action in try machine.loginComputed(reply) {
                guard case .send(let message) = action else { throw .internalError }
                actions.append(.send(message))
            }
            return actions
        }
    }

    package func streamEnded() -> RFBFailure {
        machine.streamEnded()
    }

    package func streamBroke() -> RFBFailure? {
        machine.isReadingARefusal ? machine.streamEnded() : nil
    }

    package func timeIsUp() -> RFBFailure {
        .handshakeTimeout(machine.awaiting)
    }

    package var awaiting: RFBFailure.Step { machine.awaiting }

    package var waitLimit: UInt64? { nil }

    /// Nothing to wipe: the machine keeps no answer between calls, it
    /// wipes it or hands it to the account login's computation.
    package func cancel() {}
}

/// The account login, computed by `AppleDHLogin.reply`. Its job's buffers
/// are wiped by that call on every path.
struct AccountLoginComputation: OpeningComputation {
    let job: AppleDHLogin.Job
    let random: AppleDHLogin.RandomSource

    func run(shouldStop: @escaping @Sendable () -> Bool) -> Result<(any OpeningComputationResult)?, RFBFailure> {
        Result { () throws(RFBFailure) -> (any OpeningComputationResult)? in
            try AppleDHLogin.reply(job, random: random, shouldStop: shouldStop)
        }
    }
}

extension AppleDHLogin.Reply: OpeningComputationResult {}
