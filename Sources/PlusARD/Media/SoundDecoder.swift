import AudioToolbox

/// A decoder for the sound. The system's is `SoundConverter`; the tests have
/// others. It is made and used on the queue of `SoundTrack` alone.
protocol SoundDecoder: AnyObject {
    /// Decodes one packet into `samples`, left and right in turn, which has
    /// room for exactly one packet's. An empty one stands for a packet that is
    /// lost. Anything but `noErr` means that no whole block came of it, and the
    /// decoder can go on.
    func decode(_ packet: UnsafeRawBufferPointer, into samples: UnsafeMutableBufferPointer<Float>) -> OSStatus
    /// Forgets what it has decoded.
    func reset()
}

typealias SoundDecoderMaker = @Sendable () -> Result<any SoundDecoder, DecoderError>

/// Apple's decoder for the Mac's sound (docs/protocol/ard.md 28.1 and 28.2):
/// AAC Enhanced Low Delay, 48,000 Hz, two channels, 480 samples in a packet,
/// and no configuration data.
final class SoundConverter: SoundDecoder {
    /// The packet the system is to be given.
    private struct Input {
        let bytes: UnsafeMutableRawPointer
        let description: UnsafeMutablePointer<AudioStreamPacketDescription>
        var count = 0
        /// The system has not taken it yet.
        var isThere = false
    }

    static let make: SoundDecoderMaker = {
        var (from, to) = (packets, samples)
        var made: AudioConverterRef?
        let status = AudioConverterNew(&from, &to, &made)
        guard status == noErr, let made else { return .failure(DecoderError(status: status)) }
        return .success(SoundConverter(made))
    }

    static var packets: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: ARDNumbers.MediaType.soundClock, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(ARDNumbers.MediaType.soundFrames), mBytesPerFrame: 0,
            mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0
        )
    }

    /// What `RemoteSoundBuffer` takes.
    static var samples: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: ARDNumbers.MediaType.soundClock, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1, mBytesPerFrame: 4 * channels, mChannelsPerFrame: channels, mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private static let channels: UInt32 = 2
    /// Row 71: no packet is longer.
    private static let room = ARDLimits.standard.soundPacketBytes
    /// Our own word for "no other packet". The system passes it on when it
    /// asked for one, which it does when a packet has given it nothing.
    private static let nothingCame: OSStatus = 1

    private let converter: AudioConverterRef
    private let input: UnsafeMutablePointer<Input>

    private init(_ converter: AudioConverterRef) {
        self.converter = converter
        input = .allocate(capacity: 1)
        input.initialize(to: Input(bytes: .allocate(byteCount: Self.room, alignment: 16),
                                   description: .allocate(capacity: 1)))
        input.pointee.description.initialize(to: AudioStreamPacketDescription())
    }

    deinit {
        AudioConverterDispose(converter)
        input.pointee.bytes.deallocate()
        input.pointee.description.deallocate()
        input.deallocate()
    }

    func decode(_ packet: UnsafeRawBufferPointer, into samples: UnsafeMutableBufferPointer<Float>) -> OSStatus {
        guard packet.count <= Self.room else { return kAudioConverterErr_InvalidInputSize }
        // Copied, because the system may look at it until it asks for the next
        // one.
        if let bytes = packet.baseAddress { input.pointee.bytes.copyMemory(from: bytes, byteCount: packet.count) }
        input.pointee.count = packet.count
        input.pointee.isThere = true
        let wanted = UInt32(ARDNumbers.MediaType.soundFrames)
        var frames = wanted
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: Self.channels, mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(samples.baseAddress)
        ))
        let status = AudioConverterFillComplexBuffer(converter, { _, count, list, descriptions, user in
            guard let input = user?.assumingMemoryBound(to: Input.self), input.pointee.isThere else {
                count.pointee = 0
                return SoundConverter.nothingCame
            }
            input.pointee.isThere = false
            let bytes = UInt32(input.pointee.count)
            list.pointee.mBuffers = AudioBuffer(mNumberChannels: SoundConverter.channels, mDataByteSize: bytes,
                                                mData: input.pointee.bytes)
            input.pointee.description.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: bytes
            )
            descriptions?.pointee = input.pointee.description
            count.pointee = 1
            return noErr
        }, input, &frames, &list, nil)
        guard status == noErr else { return status }
        return frames == wanted ? noErr : Self.nothingCame
    }

    func reset() { AudioConverterReset(converter) }
}
