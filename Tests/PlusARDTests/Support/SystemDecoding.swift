import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox
@testable import PlusARD

/// The system's decoder without the client's strip decoder around it: what
/// the client's pictures are compared with. One strip after the other, each
/// finished before the next.
enum SystemDecoding {
    struct Failure: Error, CustomStringConvertible {
        var step: String
        var status: OSStatus
        var description: String { "\(step) said \(status)" }
    }

    /// Every strip's pixels. `hardware`: required, or never used.
    static func decode(_ strips: EncodedStrips, hardware: Bool) throws -> [CVPixelBuffer] {
        guard let format = StripFormat(sets: strips.sets)?.description else {
            throw Failure(step: "the parameter sets", status: noErr)
        }
        let specification: [CFString: Any] = hardware
            ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
            : [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false]
        let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: StripEncoder.fullRange]
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &made
        )
        guard status == noErr, let session = made else { throw Failure(step: "making a decoder", status: status) }
        defer { VTDecompressionSessionInvalidate(session) }

        struct Out: @unchecked Sendable { var pixels: CVPixelBuffer?; var status: OSStatus = noErr }
        return try strips.strips.map { units in
            let sample = try DecoderLane.sample(units, format: format).get()
            let out = Mutex(Out())
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                status, _, image, _, _ in
                let came = Out(pixels: image, status: status)
                out.withLock { $0 = came }
            }
            let came = out.withLock { $0 }
            guard status == noErr, let pixels = came.pixels else {
                throw Failure(step: "decoding", status: status == noErr ? came.status : status)
            }
            return pixels
        }
    }
}
