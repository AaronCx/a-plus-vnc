import AudioToolbox
import Foundation
import RemoteCore
import XCTest
@testable import PlusARD

/// Sound for the tests, made and looked at in memory. Nothing here opens an
/// audio device, and nothing is ever played.
enum SoundMaker {
    static let frames = ARDNumbers.MediaType.soundFrames
    static let ms: UInt64 = 1_000_000
    /// The time from one packet to the next.
    static let step = 10 * ms

    /// A tone, left and right in turn.
    static func tone(_ frequency: Double, loudness: Float = 0.3, frames count: Int) -> [Float] {
        (0..<count).flatMap { frame -> [Float] in
            let sample = loudness * Float(sin(2 * .pi * frequency * Double(frame) / RemoteSoundBuffer.sampleRate))
            return [sample, sample]
        }
    }

    /// Sound as the packets of a Mac: AAC Enhanced Low Delay by Apple's
    /// encoder, 480 samples in each (docs/protocol/ard.md 28.1). With another
    /// number it is a kind of sound that the client does not know.
    static func packets(_ sound: [Float], samplesInEach samples: Int = frames) -> [[UInt8]] {
        final class Input {
            var sound: [Float]
            var next = 0
            let block = UnsafeMutablePointer<Float>.allocate(capacity: 2 * SoundMaker.frames)
            init(_ sound: [Float]) { self.sound = sound }
            deinit { block.deallocate() }
        }
        var (from, to) = (SoundConverter.samples, SoundConverter.packets)
        to.mFramesPerPacket = UInt32(samples)
        var made: AudioConverterRef?
        guard AudioConverterNew(&from, &to, &made) == noErr, let made else { return [] }
        defer { AudioConverterDispose(made) }
        let input = Input(sound)
        var packets: [[UInt8]] = []
        var bytes = [UInt8](repeating: 0, count: 4_096)
        while true {
            var (count, description) = (UInt32(1), AudioStreamPacketDescription())
            let status = bytes.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
                ))
                return AudioConverterFillComplexBuffer(made, { _, count, list, _, user in
                    let input = Unmanaged<Input>.fromOpaque(user!).takeUnretainedValue()
                    let frames = min(Int(count.pointee), SoundMaker.frames, (input.sound.count - input.next) / 2)
                    count.pointee = UInt32(frames)
                    guard frames > 0 else { return 1 }
                    for sample in 0..<(2 * frames) { input.block[sample] = input.sound[input.next + sample] }
                    input.next += 2 * frames
                    list.pointee.mBuffers = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames),
                                                        mData: UnsafeMutableRawPointer(input.block))
                    return noErr
                }, Unmanaged.passUnretained(input).toOpaque(), &count, &list, &description)
            }
            guard status == noErr, count == 1 else { return packets }
            let start = Int(description.mStartOffset)
            packets.append(Array(bytes[start..<(start + Int(description.mDataByteSize))]))
        }
    }

    /// A second of 440 Hz whose end fits its beginning: 100 packets with 4.4
    /// turns in each. The encoder needs two seconds until it has found the size
    /// at which it stays.
    static let loop = Array(packets(tone(440, frames: 400 * frames))[250..<350])

    /// A packet that has passed its check.
    static func packet(_ content: [UInt8], sequence: Int, source: UInt32 = 7) -> MediaPacket {
        var header = PacketMaker.header(source: source, sequence: UInt16(truncatingIfNeeded: sequence),
                                        time: UInt32(truncatingIfNeeded: sequence * frames))
        header[1] = 101
        return try! MediaPacket(opened: header + content)
    }
}

/// What came out of a buffer.
struct Heard {
    private(set) var left: [Float] = []
    private(set) var right: [Float] = []

    /// Reads as an app's audio thread does.
    @discardableResult
    mutating func read(_ buffer: RemoteSoundBuffer, _ frames: Int) -> Bool {
        var (newLeft, newRight) = ([Float](repeating: .nan, count: frames), [Float](repeating: .nan, count: frames))
        let isHeard = newLeft.withUnsafeMutableBufferPointer { left in
            newRight.withUnsafeMutableBufferPointer { right in
                buffer.read(left: left.baseAddress!, right: right.baseAddress!, frames: frames)
            }
        }
        left += newLeft
        right += newRight
        return isHeard
    }

    mutating func add(_ interleaved: [Float]) {
        for frame in 0..<(interleaved.count / 2) {
            left.append(interleaved[2 * frame])
            right.append(interleaved[2 * frame + 1])
        }
    }

    /// By the times it passes zero upwards, which is exact to one passage in
    /// the whole range.
    static func frequency(_ samples: ArraySlice<Float>) -> Double {
        let passages = zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        return Double(passages) / (Double(samples.count) / RemoteSoundBuffer.sampleRate)
    }

    /// How loud a tone is, by its power. The highest sample of all would be
    /// the noise of the encoder's as well.
    static func loudness(_ samples: ArraySlice<Float>) -> Double {
        let power: Double = samples.reduce(0) { $0 + Double($1) * Double($1) }
        return (2 * power / Double(max(samples.count, 1))).squareRoot()
    }

    static func loudest(_ samples: ArraySlice<Float>) -> Float { samples.reduce(0) { max($0, abs($1)) } }

    /// The largest fourth difference between neighbours: next to nothing for a
    /// tone, and large for a jump, which one hears as a click.
    static func click(_ samples: ArraySlice<Float>) -> Float {
        let s = Array(samples)
        guard s.count > 4 else { return 0 }
        var largest: Float = 0
        for at in 4..<s.count {
            // In three steps: older compilers give up on the whole of it.
            let outer: Float = s[at] + s[at - 4]
            let inner: Float = s[at - 1] + s[at - 3]
            let difference: Float = outer - 4 * inner + 6 * s[at - 2]
            largest = max(largest, abs(difference))
        }
        return largest
    }
}
