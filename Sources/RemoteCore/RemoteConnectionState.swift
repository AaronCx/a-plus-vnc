import Foundation

/// Where a backend's connection is. Reported through
/// `RemoteDesktopBackendDelegate.backend(_:didChangeState:)`.
public enum RemoteConnectionState: Sendable, Equatable {
    /// The transport is being opened, or the handshake is under way.
    case connecting
    /// The handshake is done: frames will arrive and input is accepted.
    case connected
    /// A close was started and has not finished.
    case disconnecting
    /// Closed. Nil is a close with no error: the owner asked for it, or the
    /// host ended the session.
    case disconnected(RemoteBackendError?)
}

/// Why a connection failed or ended, in terms every backend shares.
public struct RemoteBackendError: Error, Sendable, Equatable {
    /// The one distinction an owner acts on: whether trying again as it is
    /// can work.
    public enum Category: Sendable, Equatable {
        /// The host refused the credential, or none was supplied. The same
        /// attempt will fail the same way.
        case authentication
        /// Anything else that stopped the connection: the network, the
        /// host closing it, a protocol error.
        case connection
    }

    public var category: Category

    /// A sentence a person can read, in the backend's own words. Owners may
    /// show it as it is.
    public var message: String

    /// The host could still be reached by a session that is not encrypted,
    /// and the backend takes that step only with the person's say: an owner
    /// may offer it. Never set with `.authentication`. How the owner then
    /// asks for such a session is the backend's own configuration.
    public var offersUnencryptedRetry: Bool

    public init(_ category: Category, message: String, offersUnencryptedRetry: Bool = false) {
        self.category = category
        self.message = message
        self.offersUnencryptedRetry = offersUnencryptedRetry
    }
}

extension RemoteBackendError: LocalizedError {
    public var errorDescription: String? { message }
}
