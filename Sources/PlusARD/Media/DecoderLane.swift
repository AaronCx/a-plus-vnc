import CoreMedia
import CoreVideo
import Foundation
import PlusRFB
import RemoteCore
import VideoToolbox

/// What the parameter sets of a stream say about it (docs/protocol/ard.md
/// 25.1, step 1, and 25.3).
struct StripFormat: Sendable {
    let description: CMVideoFormatDescription
    /// The size of one strip.
    let width: Int
    let height: Int
    /// Which numbers turn its colours into RGB. ITU-R 709 when the stream
    /// does not say.
    let matrix: RemoteVideoPicture.Matrix

    /// Nil when the system can make nothing of the sets. The caller has at
    /// least one of each of the three types.
    init?(sets: [[UInt8]]) {
        var made: CMVideoFormatDescription?
        let sizes = sets.map(\.count)
        // One block of memory with all the sets, because the call wants a
        // table of pointers that are good at the same time.
        let status = sets.flatMap(\.self).withUnsafeBufferPointer { bytes -> OSStatus in
            guard var next = bytes.baseAddress else { return kCMFormatDescriptionError_InvalidParameter }
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in
                defer { next += size }
                return next
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: Int32(DecoderLane.lengthBytes), extensions: nil,
                formatDescriptionOut: &made
            )
        }
        guard status == noErr, let made else { return nil }
        description = made
        let size = CMVideoFormatDescriptionGetDimensions(made)
        width = Int(size.width)
        height = Int(size.height)
        // Not from the attachments of a decoded picture: there the system
        // puts a guess of its own (25.3).
        let named = CMFormatDescriptionGetExtension(made, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix)
        switch named as? String {
        case String(kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4): matrix = .itu601
        case String(kCMFormatDescriptionYCbCrMatrix_ITU_R_2020): matrix = .itu2020
        default: matrix = .itu709
        }
    }
}

/// What came of one strip that was given to a decoder.
///
/// Unchecked, because Core Video's buffer is not `Sendable`: it is on its way
/// from the decoder to a `RemoteVideoPicture`, and nobody writes to it.
enum DecodedStrip: @unchecked Sendable {
    case pixels(CVPixelBuffer)
    /// Decoded, so what comes after it is sound, but the system did not hand
    /// it out (25.4).
    case withheld
    /// Not tried: it needs a new session, and the last one is too young
    /// (25.4).
    case tooSoon
    /// The system's error, or 0 when it dropped the strip without one.
    case failed(OSStatus)
}

/// An error of the system's, as a thing to throw.
struct DecoderError: Error, Equatable {
    var status: OSStatus
}

/// One session of a decoder. The system's is `VideoToolboxSession`; the tests
/// have one that fails when they say so. It is used on the lane's queue alone.
protocol DecoderSession: AnyObject {
    /// Whether the session can go on with this format.
    func accepts(_ format: CMVideoFormatDescription) -> Bool
    /// Calls `done` once, on any thread, before or after it returns.
    func decode(_ sample: CMSampleBuffer, done: @escaping @Sendable (DecodedStrip) -> Void)
    /// No more strips. Those inside may still call back.
    func end()
}

typealias DecoderMaker = @Sendable (CMVideoFormatDescription) -> Result<any DecoderSession, DecoderError>

/// The place where the decoder is called, and nothing else happens.
///
/// Making a session takes up to 75 milliseconds, giving it a strip up to 3,
/// and ending one waits for the strips inside (docs/protocol/ard.md 25.1). So
/// all of it is done on this one serial queue. `StripDecoder` has the rules;
/// this follows them: a job says which session it wants, by number, and gets
/// a new one when the number has gone up or the session cannot take the job's
/// format, but not sooner than `spacing` after the last one. That pace is kept
/// here because only the session itself can say whether it takes a format.
actor DecoderLane {
    /// One strip to decode.
    struct Job: Sendable {
        /// The strip's units without the parameter sets.
        var units: [[UInt8]]
        var format: StripFormat
        var session: Int
    }

    /// The length in front of each unit, in bytes: ours to choose (25.1).
    static let lengthBytes = 4

    nonisolated let queue = DispatchSerialQueue(label: "plusard.decoder", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let make: DecoderMaker
    private let spacing: UInt64
    private let clock: @Sendable () -> UInt64
    private var session: (any DecoderSession)?
    private var number = 0
    /// When a session was made last, or could not be.
    private var lastSession: UInt64?
    /// The format the session was made for, or took last.
    private var format: CMVideoFormatDescription?
    private var isOver = false

    init(
        make: @escaping DecoderMaker, spacing: UInt64 = 0,
        clock: @escaping @Sendable () -> UInt64 = RFBOptions.standard.clock
    ) {
        self.make = make
        self.spacing = spacing
        self.clock = clock
    }

    /// Returns at once. `done` is called once for each job, on some thread,
    /// also after `end()`.
    nonisolated func decode(_ job: Job, done: @escaping @Sendable (DecodedStrip) -> Void) {
        queue.async { self.assumeIsolated { $0.perform(job, done) } }
    }

    /// Returns at once. The strips given before it are still finished, and
    /// the memory of the decoder is let go when they are.
    nonisolated func end() {
        queue.async {
            self.assumeIsolated {
                $0.isOver = true
                $0.close()
            }
        }
    }

    private func perform(_ job: Job, _ done: @escaping @Sendable (DecodedStrip) -> Void) {
        guard !isOver else { return done(.failed(kVTInvalidSessionErr)) }
        if job.session != number || (job.format.description !== format && !goesOn(with: job.format)) {
            let now = clock()
            if let lastSession, now < lastSession &+ spacing { return done(.tooSoon) }
            lastSession = now
            close()
            // Both also when the next line fails: the jobs behind this one
            // must not try again, each in its turn. The rules say when.
            number = job.session
            format = job.format.description
            switch make(job.format.description) {
            case .success(let made): session = made
            case .failure(let error): return done(.failed(error.status))
            }
        }
        format = job.format.description
        // Without a session: making this one failed, and the job was on its
        // way before the rules could ask for the next.
        guard let session else { return done(.failed(kVTInvalidSessionErr)) }
        switch Self.sample(job.units, format: job.format.description) {
        case .success(let sample): session.decode(sample, done: done)
        case .failure(let error): done(.failed(error.status))
        }
    }

    private func goesOn(with format: StripFormat) -> Bool {
        session?.accepts(format.description) ?? false
    }

    private func close() {
        session?.end()
        session = nil
        format = nil
    }

    /// The units of one strip as the system wants them: one block, a length
    /// in front of each (25.1, step 3).
    static func sample(
        _ units: [[UInt8]], format: CMVideoFormatDescription
    ) -> Result<CMSampleBuffer, DecoderError> {
        var size = units.reduce(0) { $0 + lengthBytes + $1.count }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard status == noErr, let block else { return .failure(DecoderError(status: status)) }
        var place = 0
        for unit in units {
            for part in [withUnsafeBytes(of: UInt32(unit.count).bigEndian, Array.init), unit] where !part.isEmpty {
                status = part.withUnsafeBytes { bytes in
                    guard let start = bytes.baseAddress else { return noErr }
                    return CMBlockBufferReplaceDataBytes(
                        with: start, blockBuffer: block, offsetIntoDestination: place, dataLength: bytes.count
                    )
                }
                guard status == noErr else { return .failure(DecoderError(status: status)) }
                place += part.count
            }
        }
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { return .failure(DecoderError(status: status)) }
        return .success(sample)
    }
}

/// VideoToolbox's own calls for one session, one to one, with nothing decided
/// here: what is asked of the system, and what its answers mean, is
/// `VideoToolboxSession`'s, and a test that puts other calls in their place
/// sees all of it, on a machine without the hardware too.
struct VideoToolboxCalls {
    var accepts: (CMVideoFormatDescription) -> Bool
    var decode: (CMSampleBuffer, VTDecodeFrameFlags, @escaping VTDecompressionOutputHandler) -> OSStatus
    var invalidate: () -> Void

    /// Makes a session for a format, with a decoder specification and the
    /// attributes of the pixels.
    typealias Create = @Sendable (
        CMVideoFormatDescription, _ specification: [CFString: Any], _ attributes: [CFString: Any]
    ) -> (OSStatus, VideoToolboxCalls?)

    static let create: Create = { format, specification, attributes in
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &made
        )
        return (status, made.map { session in
            VideoToolboxCalls(
                accepts: { VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: $0) },
                decode: {
                    VTDecompressionSessionDecodeFrame(session, sampleBuffer: $0, flags: $1, infoFlagsOut: nil,
                                                      outputHandler: $2)
                },
                invalidate: { VTDecompressionSessionInvalidate(session) }
            )
        })
    }
}

/// A session of the system's HEVC decoder that gives out `444f` (docs/protocol/ard.md
/// 25.1 and 25.3).
final class VideoToolboxSession: DecoderSession {
    private let calls: VideoToolboxCalls

    /// With hardware required, as the client always has it.
    static let hardware = requiringHardware(VideoToolboxCalls.create)

    /// A phone without the hardware would decode 240 strips a second on its
    /// processor, if at all.
    static func requiringHardware(_ create: @escaping VideoToolboxCalls.Create) -> DecoderMaker {
        { make($0, [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true], create) }
    }

    /// `specification`: which decoder may be taken. The tests also have one
    /// that takes the system's software.
    static func make(
        _ format: CMVideoFormatDescription, _ specification: [CFString: Any],
        _ create: VideoToolboxCalls.Create = VideoToolboxCalls.create
    ) -> Result<any DecoderSession, DecoderError> {
        // The pixel format is always named: without one the system gives out
        // a format of its own (25.3). BGRA would cost the phone more than
        // half as much again for each strip.
        let (status, calls) = create(format, specification, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ])
        guard status == noErr, let calls else {
            return .failure(DecoderError(status: status == noErr ? kVTInvalidSessionErr : status))
        }
        return .success(VideoToolboxSession(calls))
    }

    private init(_ calls: VideoToolboxCalls) {
        self.calls = calls
    }

    func accepts(_ format: CMVideoFormatDescription) -> Bool {
        calls.accepts(format)
    }

    func decode(_ sample: CMSampleBuffer, done: @escaping @Sendable (DecodedStrip) -> Void) {
        let status = calls.decode(sample, [._EnableAsynchronousDecompression]) { status, info, pixels, _, _ in
            // The flag for an interrupted picture, by its number: SDKs of the
            // oldest toolchain may not have the name. It goes before the
            // pixels, because those can be all black (25.4).
            if status != noErr {
                done(.failed(status))
            } else if info.contains(VTDecodeInfoFlags(rawValue: 1 << 4)) {
                done(.withheld)
            } else if let pixels {
                done(.pixels(pixels))
            } else {
                done(.failed(noErr))
            }
        }
        // When the call itself fails, the block above is not called
        // [Apple SDK header, `VTDecompressionSession.h`, lines 230 to 231].
        if status != noErr { done(.failed(status)) }
    }

    /// Waits for the strips inside, a few milliseconds.
    func end() {
        calls.invalidate()
    }
}
