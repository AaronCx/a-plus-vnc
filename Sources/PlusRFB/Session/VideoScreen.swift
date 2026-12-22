import RemoteCore
import Synchronization

/// The way to the frame sink for a session whose host can send its screen as
/// video as well (docs/protocol/ard.md 29.5). Each member may be called from
/// any thread and returns at once.
///
/// The pictures of both kinds reach the sink from the decoding lane, one
/// after the other, so they need no lock to keep their turns.
package struct VideoScreen: Sendable {
    /// Whether the sink can show a picture of video.
    package let canShow: @Sendable () -> Bool
    /// The next picture. With the first one video has the screen: rectangles
    /// are decoded from then on, and the sink is not told of them. Of the
    /// pictures that wait for the sink only the newest is shown.
    package let show: @Sendable (RemoteVideoPicture) -> Void
    /// No more pictures. What is shown stays until an update has changed a
    /// pixel of the surface.
    package let end: @Sendable () -> Void

    package init(canShow: @escaping @Sendable () -> Bool, show: @escaping @Sendable (RemoteVideoPicture) -> Void,
                 end: @escaping @Sendable () -> Void) {
        self.canShow = canShow
        self.show = show
        self.end = end
    }
}

/// The picture of video that waits for the decoding lane, and the word that
/// no more come (docs/protocol/ard.md 29.5). The lane looks here before every item it takes from the
/// inbox, so a picture waits for one piece of a rectangle at the most, and
/// what is said here before an item is framed is known when that item is
/// decoded.
final class VideoSlot: Sendable {
    private struct State {
        var picture: RemoteVideoPicture?
        var hasEnded = false
    }

    private let state = Mutex(State())
    /// Whether there is something to take. Read without the lock, because
    /// most sessions never have anything here.
    private let hasNews = Atomic<Bool>(false)

    /// Puts a picture in place of the one that waits. True when the caller
    /// has to wake the lane. After the end nothing is taken any more.
    func put(_ picture: RemoteVideoPicture) -> Bool {
        state.withLock { state in
            guard !state.hasEnded else { return false }
            state.picture = picture
            return !hasNews.exchange(true, ordering: .acquiringAndReleasing)
        }
    }

    /// True when the caller has to wake the lane.
    func end() -> Bool {
        state.withLock { state in
            guard !state.hasEnded else { return false }
            state.hasEnded = true
            return !hasNews.exchange(true, ordering: .acquiringAndReleasing)
        }
    }

    /// What is new since the last call, or nil.
    func take() -> (picture: RemoteVideoPicture?, hasEnded: Bool)? {
        guard hasNews.load(ordering: .acquiring) else { return nil }
        return state.withLock { state in
            hasNews.store(false, ordering: .releasing)
            defer { state.picture = nil }
            return (state.picture, state.hasEnded)
        }
    }
}
