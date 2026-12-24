import Synchronization

/// The sound of a remote computer on its way from a backend to the thread
/// that plays it: 48,000 frames a second, two channels, as `Float`. A frame
/// is one sample of each channel.
///
/// The app makes one, gives it to a backend (`RemoteDesktopBackend.sound`)
/// and reads from it wherever it plays sound. The package never touches an
/// audio device or an audio session: those belong to the app.
///
/// Two sides. The writer is the backend, and to it belong `write(_:)`,
/// `clear()` and setting `target`. The reader is the app's audio thread, and
/// to it belongs `read(left:right:frames:)`. Each side is one thread at a
/// time. `waiting`, `target` and `dryCount` may be read from any thread. No
/// side ever waits for the other, and reading takes no lock, allocates
/// nothing and takes a time that depends on `frames` alone.
///
/// What is heard:
///
/// 1. Silence until `target` frames wait, and then the frames in the order
///    they were written.
/// 2. When too few are left the buffer runs dry. That counts in `dryCount`,
///    and there is silence until `target` frames wait again.
/// 3. When the reader was away and comes back to more than 200 ms, or to a
///    buffer that had no more room, the oldest go, and it goes on with the
///    newest `target` frames of those that wait. After a long absence these
///    are from its beginning: from then on there was no room.
/// 4. Wherever two pieces of sound meet that do not belong together, or
///    sound and silence, 2 ms join them, so that nothing clicks.
///
/// The writer never writes over a frame that has not been read or passed
/// over. When there is no room, because nobody reads, it drops what it was
/// given.
///
/// Unchecked, because the frames and the reader's notes are plain memory.
/// The two counters `written` and `taken` say whose each frame is at any
/// moment, and nobody but the reader touches its notes.
public final class RemoteSoundBuffer: @unchecked Sendable {
    /// Frames in a second.
    public static let sampleRate = 48_000.0
    /// Left and right.
    public static let channelCount = 2

    /// The frames there is room for, about 340 ms. A power of two: a frame's
    /// place is its number without the upper bits.
    private static let capacity = 16_384
    /// The most frames that may wait when the reader comes, 200 ms.
    private static let limit = 9_600
    /// What `target` can be, 10 to 150 ms. It has to stay below `limit`, or
    /// letting the oldest go would leave more than is allowed to wait.
    private static let targets = 480...7_200

    /// How many frames were ever written, which is the number of the next
    /// one. Only the writer moves it, and only when the frames before it are
    /// in the memory. None of these numbers ever starts again: at this rate
    /// an `Int` lasts for millions of years.
    private let written = Atomic<Int>(0)
    /// The number of the next frame to read. Only the reader moves it, and
    /// only when it is done with the frames before it: from then on the
    /// writer may use their places.
    private let taken = Atomic<Int>(0)
    /// No frame before this one is to be heard any more. Only the writer
    /// moves it. It cannot move `taken`, because the reader may be in the
    /// middle of those frames.
    private let cleared = Atomic<Int>(0)
    /// What `written` was when there was no room the last time. It tells the
    /// reader that it was away, which the frames that wait cannot when some
    /// of the room is taken by frames that were cleared.
    private let full = Atomic<Int>(0)
    private let wanted = Atomic<Int>(1_920)
    /// Only the reader changes it.
    private let dry = Atomic<Int>(0)

    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    /// Behind a pointer, because Swift checks each access to a variable of a
    /// class while the program runs, and the audio thread needs none of that.
    private let reader: UnsafeMutablePointer<Reader>
    /// The writer's own: joins the sound behind dropped frames to the sound
    /// in front of them.
    private var gap = Seam()

    /// What the reader keeps from one call to the next.
    private struct Reader {
        /// False while it waits for `target` frames.
        var isPlaying = false
        /// The `clear()` it has carried out last.
        var cleared = 0
        /// The value of `full` it has seen last.
        var full = 0
        /// The frame it gave last.
        var left: Float = 0
        var right: Float = 0
        var seam = Seam()

        /// Every change between playing and not playing is a seam. Two of
        /// them at the same frame are one.
        @_noLocks
        mutating func play(_ plays: Bool) {
            guard plays != isPlaying else { return }
            isPlaying = plays
            seam.open(left: left, right: right)
        }
    }

    /// `target` is 40 ms at first.
    public init() {
        left = .allocate(capacity: Self.capacity)
        right = .allocate(capacity: Self.capacity)
        reader = .allocate(capacity: 1)
        // Written to once, so that the system has given the memory before
        // the audio thread reads it.
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
        reader.initialize(to: Reader())
    }

    deinit {
        left.deallocate()
        right.deallocate()
        reader.deallocate()
    }

    // MARK: The reader's side

    /// Fills `left` and `right` with `frames` samples each, always all of
    /// them: what is missing is silence. Returns false when it is silence
    /// and nothing else, because no sound was there.
    ///
    /// Made for a real-time thread. The annotation makes the compiler refuse
    /// a body that could take a lock, allocate, or call what it cannot see
    /// into; `RemoteSoundBufferTests` checks that it does.
    @_noLocks
    public func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        guard frames > 0 else { return false }
        // In this order: whoever sees a frame that was written after a
        // `clear()` then sees that `clear()` too. The other way round both
        // could happen between the two lines, and the reader would go
        // straight from the old sound to the new. A `clear()` that happens
        // between them now leaves nothing to read. No test notices when they
        // are swapped: the moment is too short to hit.
        let seen = written.load(ordering: .acquiring)
        let clearedNow = cleared.load(ordering: .acquiring)
        let end = max(seen, clearedNow)
        let target = wanted.load(ordering: .relaxed)
        var next = taken.load(ordering: .relaxed)

        // Compared with the last one and not with `next`: when everything
        // had been read the numbers are the same, and what comes is new
        // sound all the same.
        if clearedNow != reader.pointee.cleared {
            reader.pointee.cleared = clearedNow
            next = clearedNow
            reader.pointee.play(false)
        }
        var allowed = Self.limit
        let fullNow = full.load(ordering: .relaxed)
        if fullNow != reader.pointee.full {
            reader.pointee.full = fullNow
            allowed = target
        }
        if end - next > allowed {
            next = end - target
            reader.pointee.play(false)
        }
        if end - next >= target {
            reader.pointee.play(true)
        }

        var given = 0
        if reader.pointee.isPlaying {
            let there = min(frames, end - next)
            while given < there {
                let place = (next + given) & (Self.capacity - 1)
                left[given] = self.left[place]
                right[given] = self.right[place]
                given += 1
            }
            finish(left, right, from: 0, to: given)
            next += given
            if given < frames {
                dry.store(dry.load(ordering: .relaxed) + 1, ordering: .relaxed)
                reader.pointee.play(false)
            }
        }
        var isHeard = given > 0
        if reader.pointee.seam.isOpen { isHeard = true }
        var silent = given
        while silent < frames {
            left[silent] = 0
            right[silent] = 0
            silent += 1
        }
        finish(left, right, from: given, to: frames)
        taken.store(next, ordering: .releasing)
        return isHeard
    }

    /// Works an open seam into frames that are about to be given, and notes
    /// the last of them.
    @_noLocks
    private func finish(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, from first: Int, to end: Int
    ) {
        guard first < end else { return }
        var frame = first
        while frame < end, reader.pointee.seam.isOpen {
            (left[frame], right[frame]) = reader.pointee.seam.join(left: left[frame], right: right[frame])
            frame += 1
        }
        reader.pointee.left = left[end - 1]
        reader.pointee.right = right[end - 1]
    }

    // MARK: The writer's side

    /// Adds frames behind those that wait, left and right in turn. Returns
    /// at once. When there is no room for all of them, none is taken.
    public func write(_ interleaved: UnsafeBufferPointer<Float>) {
        let frames = interleaved.count / Self.channelCount
        let first = written.load(ordering: .relaxed)
        // Acquired, so that the reader's last look at a place comes before
        // the first write to it.
        guard first + frames - taken.load(ordering: .acquiring) <= Self.capacity else {
            full.store(first, ordering: .relaxed)
            // What is taken next does not follow what was taken last. Right
            // behind a `clear()` nothing is there to be joined to.
            if first > cleared.load(ordering: .relaxed) {
                let last = (first - 1) & (Self.capacity - 1)
                gap.open(left: left[last], right: right[last])
            }
            return
        }
        for frame in 0..<frames {
            var sample = (left: interleaved[2 * frame], right: interleaved[2 * frame + 1])
            if gap.isOpen {
                sample = gap.join(left: sample.left, right: sample.right)
            }
            let place = (first + frame) & (Self.capacity - 1)
            left[place] = sample.left
            right[place] = sample.right
        }
        written.store(first + frames, ordering: .releasing)
    }

    /// The frames that are written and not yet read. While the reader is in
    /// the middle of a call, those it is reading count as well.
    public var waiting: Int {
        // `written` last. It is never behind the other two, and seen in this
        // order it is not behind what was seen of them either.
        let passed = max(taken.load(ordering: .acquiring), cleared.load(ordering: .acquiring))
        return written.load(ordering: .acquiring) - passed
    }

    /// How many frames have to wait before the first one is heard, at the
    /// start and each time the buffer ran dry: what the sound can be late by
    /// without a hole, and how late it is heard. Kept between 480 and 7,200,
    /// 10 and 150 ms.
    public var target: Int {
        get { wanted.load(ordering: .relaxed) }
        set { wanted.store(min(max(newValue, Self.targets.lowerBound), Self.targets.upperBound), ordering: .relaxed) }
    }

    /// How often the buffer ran dry while it played. A `clear()` does not
    /// count, and neither does the silence before the first sound.
    public var dryCount: Int { dry.load(ordering: .relaxed) }

    /// Lets everything go that waits, as when the host starts another
    /// stream. What is heard fades out with the reader's next call, and what
    /// is written from now on is heard once `target` of it wait. Needs no
    /// reader: one that comes later finds nothing from before. Until it
    /// comes the frames keep their places, so there is no more room than
    /// before.
    public func clear() {
        cleared.store(written.load(ordering: .relaxed), ordering: .releasing)
        gap = Seam()
    }
}

/// Joins two pieces of sound that do not belong together: over 2 ms the last
/// frame of the one is held and fades out, while the other fades in. Silence
/// is a piece like any other.
///
/// A held frame and not the real sound, because a buffer that runs dry has
/// given its last frame when it learns of it. To fade that sound itself the
/// reader would have to begin before it knows whether more comes in time,
/// and would make a dip each time it does.
private struct Seam {
    private static let length = 96

    private var left: Float = 0
    private var right: Float = 0
    private var done = Seam.length

    var isOpen: Bool { done < Self.length }

    /// `left` and `right` are the last frame that was given. It may come out
    /// of a seam that is still open: this one goes on from there.
    @_noLocks
    mutating func open(left: Float, right: Float) {
        self.left = left
        self.right = right
        done = 0
    }

    /// The next frame, made of the held one and one of the new piece. The
    /// share of the new one begins and ends level, which is softer than a
    /// straight line and needs no table and no cosine.
    @_noLocks
    mutating func join(left: Float, right: Float) -> (left: Float, right: Float) {
        done += 1
        let time = Float(done) / Float(Self.length)
        let share = time * time * (3 - 2 * time)
        return (self.left * (1 - share) + left * share, self.right * (1 - share) + right * share)
    }
}
