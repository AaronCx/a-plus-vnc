import RemoteCore
import Synchronization

/// The time stamps of one stream of pictures as a time that a sink can count
/// with (docs/protocol/ard.md 23.1): in seconds, without the wrap of their 32
/// bits, and falling never.
///
/// It lives as long as the stream, which is one offer's video: another offer
/// brings time stamps that begin anywhere (27).
struct HostClock {
    /// No two streams of the app get the same number, whatever session they are
    /// of: a sink may outlive the connection.
    private static let streams = Atomic<Int>(0)

    private var stream = HostClock.newStream()
    private var last: UInt32?
    /// Since the first picture, in the units of the time stamps.
    private var units: Int64 = 0

    private static func newStream() -> Int { streams.add(1, ordering: .relaxed).newValue }

    /// The time of a picture. They come in the order in which they are decoded,
    /// so a time stamp that lies behind the last one is a new beginning (23.3,
    /// item 8).
    mutating func time(of timeStamp: UInt32) -> RemoteVideoPicture.HostTime {
        // By the shorter way round, like all counters.
        let step = Int64(Int32(bitPattern: timeStamp &- (last ?? timeStamp)))
        last = timeStamp
        if step < 0 {
            stream = Self.newStream()
            units = 0
        } else {
            // More than a host can fill in the life of a session.
            units &+= step
        }
        return RemoteVideoPicture.HostTime(stream: stream, seconds: Double(units) / ARDNumbers.MediaType.pictureClock)
    }
}
