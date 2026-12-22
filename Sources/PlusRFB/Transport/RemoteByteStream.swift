import Foundation

/// One reliable, ordered byte stream to a host: a TCP connection, a tunnel's
/// channel, or a test's script (docs/protocol/rfb.md, section 2.1).
///
/// This is the seam between the client and whatever carries its bytes. The
/// client never learns which it is, and `path` tells it no more than where a
/// network connection ended. An implementation is `Sendable`: its
/// methods are called from the queue it was started on, and `cancel()` from
/// any thread.
package protocol RemoteByteStream: AnyObject, Sendable {
    /// Begins connecting. Every event arrives on `queue`, in order. `.ready`
    /// comes at most once; `.ended` comes exactly once and is the last event,
    /// also after `cancel()`. A second call does nothing.
    func start(queue: DispatchSerialQueue, handler: @escaping @Sendable (RemoteByteStreamEvent) -> Void)

    /// Asks for the next piece, 1 to `maximumLength` bytes. One call is
    /// answered by one `.bytes`, or by `.ended`. At most one call is
    /// outstanding. No call, no bytes: this is the backpressure that holds a
    /// host back when the client is behind.
    func receive(maximumLength: Int)

    /// Queues bytes after everything sent before. Progress is reported as
    /// `.sent`.
    func send(_ bytes: Data)

    /// Stops. Safe to call twice and from any thread.
    func cancel()

    /// Where the stream's network connection ended up. Nil for a stream that
    /// is none, and for one that is, until a moment after `.ready`. From any
    /// thread.
    var path: RemoteStreamPath? { get }
}

extension RemoteByteStream {
    package var path: RemoteStreamPath? { nil }
}

/// A numeric IP address.
package struct RemoteAddress: Sendable, Equatable {
    /// 4 bytes for IPv4, 16 for IPv6, in the order of the wire.
    package let bytes: [UInt8]
    /// The number of the interface that an IPv6 address which holds for one
    /// link only belongs to; else 0.
    package let scope: UInt32

    /// Nil when `bytes` is neither kind.
    package init?(bytes: [UInt8], scope: UInt32 = 0) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = bytes
        self.scope = scope
    }

    package var isIPv4: Bool { bytes.count == 4 }

    var isLoopback: Bool {
        isIPv4 ? bytes[0] == 127 : bytes.last == 1 && bytes.dropLast().allSatisfy { $0 == 0 }
    }
}

/// The two ends of a stream's network connection, for whoever has to reach
/// the same host beside it (docs/protocol/ard.md 21.5).
package struct RemoteStreamPath: Sendable, Equatable {
    /// What the connection reached: the host, or the proxy it goes through.
    package let address: RemoteAddress
    /// The address of this device that it leaves from.
    package let ownAddress: RemoteAddress
    package let usesProxy: Bool

    package init(address: RemoteAddress, ownAddress: RemoteAddress, usesProxy: Bool = false) {
        self.address = address
        self.ownAddress = ownAddress
        self.usesProxy = usesProxy
    }

    /// Whether UDP to `address` can reach the host the stream talks to. Not
    /// when the connection ends on this device, as an SSH forward does,
    /// unless a test says that `loopbackCounts`.
    package func isDirect(loopbackCounts: Bool = false) -> Bool {
        !usesProxy && (loopbackCounts || !(address.isLoopback || address == ownAddress))
    }
}

/// What a `RemoteByteStream` reports, in order, on the queue it was started
/// with.
package enum RemoteByteStreamEvent: Sendable, Equatable {
    /// The stream is open: bytes can be sent and asked for.
    case ready
    /// The answer to one `receive`. Never empty.
    case bytes(Data)
    /// This many more bytes have left the process.
    case sent(Int)
    /// The stream is over. Nothing follows.
    case ended(RemoteByteStreamEnd)
}

/// Why a `RemoteByteStream` ended.
package enum RemoteByteStreamEnd: Sendable, Equatable {
    /// The other side closed, and everything it sent has been delivered.
    case closedByPeer
    /// `cancel()` was called. Whatever the system reported after that, this
    /// is the end the stream reports.
    case cancelled
    /// Nothing is listening at the address. The text is the system's own.
    case refused(String)
    /// The host could not be reached, or did not answer in time. The text is
    /// the system's own.
    case unreachable(String)
    /// The other side threw the stream away (TCP's reset) in place of
    /// closing it, also in the moment it was opened. What it had sent may be
    /// lost. The text is the system's own.
    case reset(String)
    /// The stream broke once it was open, and not by the other side's doing
    /// as far as the system says. The text is the system's own.
    case failed(String)
}
