import RemoteCore
import Synchronization

/// Where the owner of a backend puts the buffer for the Mac's sound
/// (docs/protocol/ard.md 28.5): nil is off. The backend has one of these for
/// its whole life, so each connection that it makes finds the buffer here.
///
/// A buffer has one writer at a time, and the owner may give it to another
/// backend as soon as it is taken from this one. So a writer claims the buffer
/// first, and the claim ends when the owner sets something else or when
/// another connection of this backend claims it. All writing happens under a
/// lock: once `buffer` is set, nobody writes to the one before any more.
/// The app's audio thread reads from the buffer itself and never comes here.
final class SoundOutlet: Sendable {
    private struct Content {
        var buffer: RemoteSoundBuffer?
        /// The number of the last claim. Another one ends it.
        var claim = 0
        var changed: (@Sendable () -> Void)?
    }

    private let content = Mutex(Content())

    var buffer: RemoteSoundBuffer? {
        get { content.withLock { $0.buffer } }
        set {
            let changed = content.withLock { content -> (@Sendable () -> Void)? in
                guard newValue !== content.buffer else { return nil }
                content.buffer = newValue
                content.claim += 1
                return content.changed
            }
            changed?()
        }
    }

    var isOn: Bool { content.withLock { $0.buffer != nil } }

    /// `changed` is called whenever the owner has set another buffer or none,
    /// on the owner's thread. It takes the place of the one before.
    func listen(_ changed: @escaping @Sendable () -> Void) {
        content.withLock { $0.changed = changed }
    }

    /// The caller is the writer from now on. Nil when there is no buffer.
    func claim() -> Int? {
        content.withLock { content in
            guard content.buffer != nil else { return nil }
            content.claim += 1
            return content.claim
        }
    }

    /// Does something with the buffer, or nothing when the claim is over. Not
    /// for long: the owner may be waiting to take it back.
    @discardableResult
    func use<Answer: Sendable>(_ claim: Int, _ body: (RemoteSoundBuffer) -> Answer) -> Answer? {
        content.withLock { content in
            guard claim == content.claim, let buffer = content.buffer else { return nil }
            return body(buffer)
        }
    }
}
