import CoreMedia
import CoreVideo
import RemoteCore
import Synchronization
import VideoToolbox
import XCTest
@testable import PlusARD

/// What the client asks of VideoToolbox and what it makes of the answers
/// (docs/protocol/ard.md 25.1, 25.3 and 25.4). All but the last two tests
/// have a script in place of the system's calls and run on every machine.
final class VideoToolboxSessionTests: XCTestCase {
    /// VideoToolbox's calls, written down and answered by the test.
    private final class Script: Sendable {
        struct Creation: Sendable {
            var requiresHardware: Bool?
            var enablesHardware: Bool?
            var specificationCount: Int
            var pixelFormat: OSType?
            var hasSurface: Bool
            var isForMetal: Bool?
        }
        /// One answer to a strip: what the block is called with, or nil when
        /// the call itself fails with `status`.
        struct Answer: @unchecked Sendable {
            var status: OSStatus = noErr
            var output: (status: OSStatus, info: VTDecodeInfoFlags, pixels: CVPixelBuffer?)?
        }
        struct State {
            var creations: [Creation] = []
            var refusal: OSStatus?
            var givesNothing = false
            var flags: [VTDecodeFrameFlags] = []
            var answer = Answer()
            var accepts = false
            var invalidated = 0
        }
        let state = Mutex(State())

        var create: VideoToolboxCalls.Create {
            { _, specification, attributes in
                let creation = Creation(
                    requiresHardware: specification[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] as? Bool,
                    enablesHardware: specification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] as? Bool,
                    specificationCount: specification.count,
                    pixelFormat: attributes[kCVPixelBufferPixelFormatTypeKey] as? OSType,
                    hasSurface: attributes[kCVPixelBufferIOSurfacePropertiesKey] is [CFString: Any],
                    isForMetal: attributes[kCVPixelBufferMetalCompatibilityKey] as? Bool
                )
                let (refusal, givesNothing) = self.state.withLock { state in
                    state.creations.append(creation)
                    return (state.refusal, state.givesNothing)
                }
                if let refusal { return (refusal, nil) }
                if givesNothing { return (noErr, nil) }
                return (noErr, VideoToolboxCalls(
                    accepts: { _ in self.state.withLock { $0.accepts } },
                    decode: { _, flags, block in
                        let answer = self.state.withLock { state in
                            state.flags.append(flags)
                            return state.answer
                        }
                        if let output = answer.output {
                            block(output.status, output.info, output.pixels, .invalid, .invalid)
                        }
                        return answer.status
                    },
                    invalidate: { self.state.withLock { $0.invalidated += 1 } }
                ))
            }
        }
    }

    private func format() throws -> CMVideoFormatDescription {
        try XCTUnwrap(StripFormat(sets: CarriedStrips.small.sets)).description
    }

    private func session(_ script: Script) throws -> any DecoderSession {
        try VideoToolboxSession.requiringHardware(script.create)(format()).get()
    }

    private static func pixels() throws -> CVPixelBuffer {
        guard case .pixels(let pixels) = ScriptedDecoder.pixels(width: 128, height: 32) else {
            throw DecoderError(status: kVTAllocationFailedErr)
        }
        return pixels
    }

    /// What a strip comes back as, in short words. More than one, or none,
    /// would be a fault.
    private func decode(_ answer: Script.Answer) throws -> [String] {
        let script = Script()
        script.state.withLock { $0.answer = answer }
        let words = Mutex<[String]>([])
        let sample = try DecoderLane.sample([[0x28, 1, 0]], format: format()).get()
        try session(script).decode(sample) { result in
            words.withLock {
                switch result {
                case .pixels: $0.append("pixels")
                case .withheld: $0.append("withheld")
                case .tooSoon: $0.append("too soon")
                case .failed(let status): $0.append("failed \(status)")
                }
            }
        }
        return words.withLock { $0 }
    }

    // MARK: What is asked of the system

    /// The promise of the whole unit: hardware or nothing.
    func testHardwareIsRequired() throws {
        let script = Script()
        _ = try session(script)
        let made = try XCTUnwrap(script.state.withLock { $0.creations }.first)
        XCTAssertEqual(made.requiresHardware, true)
        XCTAssertNil(made.enablesHardware, "it would say nothing beside the other")
        XCTAssertEqual(made.specificationCount, 1)
    }

    /// And when the system has none, there is no session, and nothing else is
    /// tried.
    func testWithoutTheHardwareThereIsNoSession() throws {
        let script = Script()
        script.state.withLock { $0.refusal = -12906 }
        let made = VideoToolboxSession.requiringHardware(script.create)(try format())
        XCTAssertThrowsError(try made.get()) { XCTAssertEqual($0 as? DecoderError, DecoderError(status: -12906)) }
        XCTAssertEqual(script.state.withLock { $0.creations.count }, 1)

        // Neither an error nor a session.
        let empty = Script()
        empty.state.withLock { $0.givesNothing = true }
        let none = VideoToolboxSession.requiringHardware(empty.create)(try format())
        XCTAssertThrowsError(try none.get()) { XCTAssertEqual($0 as? DecoderError, DecoderError(status: -12903)) }
    }

    /// Pixels that a sink can use as Metal textures without a copy.
    func testThePixelsAreAskedForAsTheSinkNeedsThem() throws {
        let script = Script()
        _ = try session(script)
        let made = try XCTUnwrap(script.state.withLock { $0.creations }.first)
        XCTAssertEqual(made.pixelFormat, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange)
        XCTAssertTrue(made.hasSurface, "on an IOSurface")
        XCTAssertEqual(made.isForMetal, true)
    }

    /// Strips may be decoded side by side, and none may be held back for its
    /// order in time.
    func testStripsAreDecodedAsynchronouslyAndNotHeldBack() throws {
        let script = Script()
        let sample = try DecoderLane.sample([[0x28, 1, 0]], format: format()).get()
        try session(script).decode(sample) { _ in }
        XCTAssertEqual(script.state.withLock { $0.flags }.map(\.rawValue), [1])
    }

    // MARK: What its answers mean (25.4)

    func testWhatComesOfAStrip() throws {
        let pixels = try Self.pixels()
        let interrupted = VTDecodeInfoFlags(rawValue: 1 << 4)
        let dropped = VTDecodeInfoFlags.frameDropped
        let cases: [(String, OSStatus, VTDecodeInfoFlags, CVPixelBuffer?)] = [
            ("pixels", noErr, [], pixels),
            ("pixels", noErr, [.asynchronous, .imageBufferModifiable], pixels),
            ("withheld", noErr, interrupted, nil),
            ("withheld", noErr, [interrupted, .asynchronous], pixels),
            ("failed 0", noErr, dropped, nil),
            ("failed 0", noErr, [], nil),
            ("failed -12909", -12909, [], nil),
            ("failed -12909", -12909, interrupted, pixels),
        ]
        for (word, status, info, image) in cases {
            XCTAssertEqual(try decode(Script.Answer(output: (status, info, image))), [word],
                           "\(status), flags \(info.rawValue), \(image == nil ? "no " : "")pixels")
        }
    }

    /// When the call itself fails the block is never called. The strip still
    /// comes back, once: the strip decoder counts what is inside.
    func testTheCallsOwnErrorIsTheStrips() throws {
        XCTAssertEqual(try decode(Script.Answer(status: -12903)), ["failed -12903"])
    }

    /// The same through the strip decoder: nothing stays inside.
    func testStripsWhoseCallFailedAreNotInsideForEver() {
        let script = Script()
        script.state.withLock { $0.answer = Script.Answer(status: -12909) }
        let run = StripRun(make: VideoToolboxSession.requiringHardware(script.create))
        for picture in 1...5 { run.send(picture, key: true) }
        XCTAssertEqual(run.told, Array(repeating: "key decoder(-12909)", count: 20))
        XCTAssertTrue(run.decoder.queue.sync { run.decoder.assumeIsolated { $0.isEmpty } })
    }

    func testASessionIsAskedWhetherItTakesAFormat() throws {
        let script = Script()
        let session = try session(script)
        XCTAssertFalse(session.accepts(try format()))
        script.state.withLock { $0.accepts = true }
        XCTAssertTrue(session.accepts(try format()))
    }

    /// Every session that was made is invalidated: the one that another
    /// replaces, and the last one at the end.
    func testEverySessionIsInvalidated() {
        let script = Script()
        script.state.withLock { $0.answer = Script.Answer(status: -12903) }
        let run = StripRun(make: VideoToolboxSession.requiringHardware(script.create))
        run.send(1, key: true)
        XCTAssertEqual(script.state.withLock { $0.invalidated }, 0)
        run.pass(milliseconds: 250)
        run.send(2, key: true)
        XCTAssertEqual(script.state.withLock { $0.creations.count }, 2)
        XCTAssertEqual(script.state.withLock { $0.invalidated }, 1)
        run.decoder.end()
        run.settle()
        XCTAssertEqual(script.state.withLock { $0.invalidated }, 2)
    }

    // MARK: The system itself

    /// A codec that no hardware we know decodes, so that this holds on a Mac
    /// with and without 4:4:4: the system has a decoder for it, and the
    /// client's own maker does not get it.
    func testTheSystemRefusesSoftwareWhenHardwareIsRequired() throws {
        var made: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H263, width: 352, height: 288,
                                       extensions: nil, formatDescriptionOut: &made)
        let old = try XCTUnwrap(made)
        guard case .success(let software) = VideoToolboxSession.make(old, [:]) else {
            if VideoMachine.isSimulator { throw XCTSkip("this simulator does not decode the old codec at all") }
            return XCTFail("the system does not decode the old codec any more: take another")
        }
        software.end()
        XCTAssertThrowsError(try VideoToolboxSession.hardware(old).get()) {
            XCTAssertEqual($0 as? DecoderError, DecoderError(status: -12906))
        }
    }

    /// The pixels that really come out.
    func testThePixelsAreOnASurface() throws {
        try VideoMachine.needAnyDecoder()
        let run = VideoRun(height: 128, make: StripDecoderVideoTests.software)
        run.send(CarriedStrips.small)
        _ = run.wait(pictures: 1)
        let strips = try XCTUnwrap(run.pictures.first).strips
        for strip in strips {
            XCTAssertNotNil(CVPixelBufferGetIOSurface(strip.pixels))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(strip.pixels), kCVPixelFormatType_444YpCbCr8BiPlanarFullRange)
        }
        run.decoder.end()
    }
}
