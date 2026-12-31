import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

/// Strips of 4:4:4 video as a host sends them, cut into their units.
struct EncodedStrips: Sendable {
    var width: Int
    var height: Int
    /// The parameter sets, types 32, 33 and 34, one of each or more.
    var sets: [[UInt8]]
    /// The units of each strip, in decoding order, without the sets.
    var strips: [[[UInt8]]]

    /// The strip's units as a Mac sends them: all four strips of a picture
    /// that begins with a key picture have the sets in front, although only
    /// the first of them is one (docs/protocol/ard.md 24.1 and 24.2).
    func units(_ index: Int) -> [[UInt8]] {
        let isKey = strips[index - index % 4].contains { (16...23).contains($0[0] >> 1 & 63) }
        return isKey ? sets + strips[index] : strips[index]
    }
}

/// Makes such strips with this machine's own encoder. Four sources that one
/// decoder reads in turn (ard.md 24.2) are consecutive pictures of one
/// stream here: each strip is predicted from the one before it, whatever its
/// place, and only the first is a key picture.
enum StripEncoder {
    /// Why no strips came out: the step, and what the system said.
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static let fullRange = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
    static let narrowRange = kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange

    /// Encodes `count` pictures of `width` by `height`, each drawn by `draw`
    /// into a buffer that is locked for writing. `keyEvery`: a new key
    /// picture after so many. `reorders`: some are made from later ones, and are
    /// decoded behind those.
    static func encode(
        width: Int, height: Int, count: Int, format: OSType = fullRange, quality: Double = 0.8,
        matrix: CFString? = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2, keyEvery: Int = 1_000_000,
        reorders: Bool = false, draw: (CVPixelBuffer, Int) -> Void
    ) throws -> EncodedStrips {
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made
        )
        guard status == noErr, let session = made else { throw Failure(description: "no HEVC encoder (\(status))") }
        defer { VTCompressionSessionInvalidate(session) }

        // The encoder's own list of profiles is asked; no name is assumed.
        var supported: CFDictionary?
        VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supported)
        let entry = (supported as? [String: Any])?[kVTCompressionPropertyKey_ProfileLevel as String] as? [String: Any]
        let profiles = entry?[kVTPropertySupportedValueListKey as String] as? [String] ?? []
        guard let profile = profiles.first(where: { $0.contains("444") && !$0.contains("44410") }) else {
            throw Failure(description: "the HEVC encoder has no 4:4:4 profile, only \(profiles)")
        }
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_ProfileLevel: profile,
            kVTCompressionPropertyKey_AllowFrameReordering: reorders,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: keyEvery,
            kVTCompressionPropertyKey_Quality: quality,
        ]
        if let matrix { properties[kVTCompressionPropertyKey_YCbCrMatrix] = matrix }
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            guard status == noErr else { throw Failure(description: "\(key) was refused (\(status))") }
        }

        let output = Mutex<(strips: [[[UInt8]]], sets: [[UInt8]], error: OSStatus)>(([], [], noErr))
        for index in 0..<count {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, width, height, format, attributes, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw Failure(description: "no pixel buffer (\(status))")
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            draw(buffer, index)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let encoded = VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 240), duration: .invalid,
                frameProperties: nil, infoFlagsOut: nil
            ) { status, _, sample in
                let units = sample.map(units(of:)) ?? []
                let sets = sample.flatMap(CMSampleBufferGetFormatDescription).map(parameterSets(of:)) ?? []
                output.withLock {
                    if status != noErr || units.isEmpty { $0.error = status == noErr ? -1 : status }
                    $0.strips.append(units)
                    if $0.sets.isEmpty { $0.sets = sets }
                }
            }
            guard encoded == noErr else { throw Failure(description: "encoding failed (\(encoded))") }
        }
        let finished = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let (strips, sets, error) = output.withLock { $0 }
        guard finished == noErr, error == noErr, strips.count == count else {
            throw Failure(description: "encoding ended with \(finished), \(error), \(strips.count) of \(count)")
        }
        return EncodedStrips(width: width, height: height, sets: sets, strips: strips)
    }

    /// The units of a sample, whose lengths stand in front of them.
    private static func units(of sample: CMSampleBuffer) -> [[UInt8]] {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return [] }
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes)
        var units: [[UInt8]] = []
        var at = 0
        while at + 4 < bytes.count {
            let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            units.append(Array(bytes[(at + 4)..<min(bytes.count, at + 4 + length)]))
            at += 4 + length
        }
        return units
    }

    private static func parameterSets(of format: CMFormatDescription) -> [[UInt8]] {
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        return (0..<count).compactMap { index in
            var bytes: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            return bytes.map { Array(UnsafeBufferPointer(start: $0, count: size)) }
        }
    }
}

/// What the tests draw and what they read back.
enum Pixels {
    /// Writes every pixel of a locked buffer: brightness, and both colours.
    static func fill(_ buffer: CVPixelBuffer, _ pixel: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8)) {
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let color = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self)
        else { return }
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let colorRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<CVPixelBufferGetHeight(buffer) {
            for x in 0..<CVPixelBufferGetWidth(buffer) {
                let (brightness, blue, red) = pixel(x, y)
                luma[y * lumaRow + x] = brightness
                color[y * colorRow + 2 * x] = blue
                color[y * colorRow + 2 * x + 1] = red
            }
        }
    }

    /// One pixel: brightness, blue difference, red difference.
    static func at(_ x: Int, _ y: Int, of buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let color = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return [] }
        let place = y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + 2 * x
        return [luma.load(fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x, as: UInt8.self),
                color.load(fromByteOffset: place, as: UInt8.self),
                color.load(fromByteOffset: place + 1, as: UInt8.self)]
    }

    /// A sum over the pixels and not over the padding of the rows (FNV-1a).
    /// HEVC decoding is exact, so every decoder has to reach the same one.
    static func sum(_ buffer: CVPixelBuffer) -> UInt64 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var sum: UInt64 = 0xcbf2_9ce4_8422_2325
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return 0 }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let row = CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane == 0 ? 1 : 2)
            for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                for byte in UnsafeRawBufferPointer(start: base + y * stride, count: row) {
                    sum = (sum ^ UInt64(byte)) &* 0x100_0000_01b3
                }
            }
        }
        return sum
    }

    /// The test picture's strip number `index` of the stream: a coarse
    /// pattern that moves from strip to strip, with a colour that changes
    /// from one pixel to the next in the rows from 8 to 15. A block at the
    /// top left, 16 by 8, is `level(index)` bright, so that a test can read
    /// from a decoded strip which one it is.
    static func pattern(_ buffer: CVPixelBuffer, _ index: Int) {
        fill(buffer) { x, y in
            if x < 16, y < 8 { return (level(index), 128, 128) }
            let wave = UInt8(60 + (x / 16 * 40 + y / 8 * 24 + index * 8) % 140)
            if (8..<16).contains(y) { return (128, x % 2 == 0 ? 60 : 200, x % 2 == 0 ? 200 : 60) }
            return (wave, UInt8(100 + index % 5 * 8), UInt8(150 - index % 7 * 6))
        }
    }

    static func level(_ index: Int) -> UInt8 { UInt8(30 + index % 24 * 8) }
}
