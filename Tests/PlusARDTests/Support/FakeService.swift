import Synchronization

/// What the connections to one Mac have in common, as a real one was seen
/// (docs/protocol/ard.md 33.16). For a second after the end of a session with
/// video its clean-up goes on, and closes a connection that comes meanwhile as
/// well. From then on it closes every other one too, until its service has ended
/// by itself, 15 seconds after the last viewer left; then a new service takes
/// them.
final class FakeService: Sendable {
    private struct State {
        /// When the last session with video ended.
        var left: UInt64?
        var isRefusing = false
        var refused = 0
    }

    /// So many nanoseconds are one of its seconds.
    let second: UInt64
    private let state = Mutex(State())

    init(second: UInt64 = 1_000_000_000) { self.second = second }

    /// How many connections it has closed at once.
    var refused: Int { state.withLock { $0.refused } }

    /// A session with video has ended, as the Mac sees it.
    func left(at now: UInt64 = FakeMediaMac.now()) {
        state.withLock { ($0.left, $0.isRefusing) = (now, false) }
    }

    /// A connection comes. Whether it is served.
    func takes(at now: UInt64 = FakeMediaMac.now()) -> Bool {
        state.withLock { state in
            guard let left = state.left else { return true }
            if now < left + second { state.isRefusing = true }
            guard state.isRefusing, now < left + 15 * second else {
                (state.left, state.isRefusing) = (nil, false)
                return true
            }
            state.refused += 1
            return false
        }
    }
}
