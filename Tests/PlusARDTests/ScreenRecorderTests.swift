import RemoteCore
import XCTest
@testable import PlusARD
@testable import PlusRFB

/// The sink of these tests keeps to `RemoteFrameSink`: calls of a source that
/// is not the latest any more are dropped. A backend starts none after the end
/// of a connection, so one can come late and no second one.
final class ScreenRecorderTests: XCTestCase {
    private final class Source {}

    private func drawn(by source: Source, on screen: ScreenRecorder) throws {
        screen.attach(source: source)
        let surface = try RFBFramebuffer.make(size: RemotePixelSize(width: 4, height: 4), limits: .standard)
        surface.endWriting()
        screen.framebufferDidChange(surface, source: source)
        screen.framebufferDidUpdate(surface, x: 0, y: 0, width: 4, height: 4, source: source)
        screen.framebufferUpdateDidEnd(source: source)
    }

    func testOneLateCallOfASourceThatIsGone() throws {
        for isReplaced in [true, false] {
            let screen = ScreenRecorder(queueLabel: nil)
            let (old, new) = (Source(), Source())
            try drawn(by: old, on: screen)
            if !isReplaced { screen.detach(source: old) }
            screen.attach(source: new)
            let calls = screen.recorded.count
            screen.framebufferUpdateDidEnd(source: old)
            XCTAssertEqual(screen.problems, [], "replaced \(isReplaced)")
            XCTAssertEqual(screen.recorded.count, calls)
            screen.framebufferUpdateDidEnd(source: old)
            XCTAssertEqual(screen.problems.count, 1, "a second one was not under way")
        }
    }

    func testACallOfASourceThatNeverHadTheSink() throws {
        let screen = ScreenRecorder(queueLabel: nil)
        try drawn(by: Source(), on: screen)
        screen.framebufferUpdateDidEnd(source: Source())
        XCTAssertFalse(screen.problems.isEmpty)
    }
}
