/// The zlib picture (docs/protocol/rfb.md 7.9): the rectangle as Raw sends
/// it, compressed in the connection's one zlib stream for this encoding.
/// Its bytes go through the decompressor a piece at a time, and what comes
/// out goes to Raw's path, row by row: never one buffer the size of the
/// rectangle. Exactly `width * height * bytesPerPixel` bytes must come out.
struct ZlibPictureDecoder {
    private var block: InflateBlock
    private var raw: RawDecoder

    /// `room` is where the decompressed bytes land before Raw's path takes
    /// them; it holds nothing between calls.
    init(width: Int, height: Int, scratch: DecodeScratch, room: UnsafeMutableRawBufferPointer) {
        let expected = width * height * scratch.layout.bytesPerPixel
        block = InflateBlock(expected: expected, streamMayEnd: false, room: room, named: "zlib picture")
        raw = RawDecoder(width: width, height: height, scratch: scratch)
    }

    /// The rectangle's next compressed bytes.
    mutating func feed(_ bytes: UnsafeRawBufferPointer, into canvas: PixelCanvas, using scratch: DecodeScratch,
                       stream: Inflater) throws(RFBFailure) {
        // The two parts are taken out while the one feeds the other.
        var block = self.block
        var raw = self.raw
        defer {
            self.block = block
            self.raw = raw
        }
        try block.feed(bytes, using: stream) { (out: UnsafeRawBufferPointer) throws(RFBFailure) in
            try raw.feed(out, into: canvas, using: scratch)
        }
    }

    /// After the last compressed byte: every pixel came, and no more.
    func finish() throws(RFBFailure) {
        try block.finish()
        try raw.finish()
    }
}
