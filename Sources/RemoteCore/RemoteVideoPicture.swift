import CoreVideo
import Foundation

/// One whole picture of a video stream, as a backend decoded it and a sink
/// draws it: the second kind of picture beside `RemoteFrameSurface`.
///
/// Why a second kind. A surface is one block of BGRA that the backend goes on
/// writing into, so a sink has to copy what changed while the backend waits.
/// A video picture is finished when it arrives and is never written again:
/// the sink can keep it, draw it when the display is ready, and let it go.
/// It comes as the decoder made it, in up to four strips and in brightness
/// and colour, because turning it into one BGRA surface first would cost a
/// second pass over every pixel.
///
/// A picture can be made only when its strips cover it, from the top row to
/// the bottom one, with no gap and nothing twice. A sink draws them one below
/// the other and need not check. Where the host left out a part, or a part was
/// lost, the strip is that of the picture before, in the same buffer.
///
/// Each picture holds memory of the decoder's. A sink lets go of one as soon
/// as a newer one is on the screen and the GPU is done with it.
public struct RemoteVideoPicture: Sendable {
    /// The most strips a picture has.
    public static let maximumStripCount = 4

    /// A band of the picture over its whole width.
    ///
    /// Unchecked, because Core Video's buffer is not `Sendable`: nobody
    /// writes to these pixels after the strip is made. The decoder may still
    /// read them to make the next picture from, which is why a sink must not
    /// write to them either.
    public struct Strip: @unchecked Sendable {
        /// The pixels: 8 bits, two planes, the first with brightness, the
        /// second with both colour values for every pixel
        /// (`kCVPixelFormatType_444YpCbCr8BiPlanarFullRange`, or
        /// `...VideoRange`). It can have more rows than are shown, and more
        /// columns than the picture: the picture is at its top left. For
        /// reading only.
        public let pixels: CVPixelBuffer
        /// The row of the picture that the first row of `pixels` is.
        public let firstRow: Int
        /// How many rows of `pixels`, from its first, belong to the picture.
        public let rowCount: Int

        public init(pixels: CVPixelBuffer, firstRow: Int, rowCount: Int) {
            self.pixels = pixels
            self.firstRow = firstRow
            self.rowCount = rowCount
        }
    }

    /// Which numbers turn brightness and colour into red, green and blue,
    /// by the ITU-R recommendation they come from.
    public enum Matrix: Sendable {
        case itu601
        case itu709
        case itu2020
    }

    /// When the host took a picture, by the host's own clock: how evenly it
    /// took them, however unevenly the network let them arrive.
    public struct HostTime: Sendable, Equatable {
        /// Which count `seconds` belongs to. A new stream begins a new count,
        /// and no number comes twice while the app runs, in no session. Between
        /// two counts nothing can be compared.
        public let stream: Int
        /// Seconds on the host's clock. Only the difference between two
        /// pictures of one `stream` means anything: it begins anywhere, does
        /// not wrap, and never falls.
        ///
        /// It is the host's word. One that is wrong or hostile can let it jump
        /// ahead as far as it likes, so a sink that shows pictures by it needs
        /// `arrivalTime` as well, and a bound.
        public let seconds: TimeInterval

        public init(stream: Int, seconds: TimeInterval) {
            self.stream = stream
            self.seconds = seconds
        }
    }

    /// The picture's size in pixels.
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// From the top to the bottom, one to `maximumStripCount` of them, all in
    /// the same pixel format.
    public let strips: [Strip]
    /// To be taken from here. An attachment of the pixel buffers can say
    /// something else, because the system puts a guess there when the
    /// stream does not tell.
    public let matrix: Matrix
    /// Whether brightness runs from 0 to 255, or from 16 to 235 as in
    /// television. It is read from the pixel format of the strips.
    public let isFullRange: Bool
    /// The host's own number for the moment the picture belongs to, in the
    /// units of the backend's protocol. It tells two pictures apart. It says
    /// nothing about this device's clock, and it starts again from 0 after
    /// its largest value.
    public let timeStamp: UInt32
    /// When the first byte of the picture arrived, in seconds on the clock of
    /// `ProcessInfo.systemUptime`, which is also a display link's: what a
    /// sink subtracts from the time of showing it to know the picture's age.
    public let arrivalTime: TimeInterval
    /// When the host took it, by its own clock. Nil when the backend does not
    /// know.
    public let hostTime: HostTime?

    /// Nil when the strips do not make up a picture of this size: when there
    /// are none or too many, when they leave a gap, overlap or stand out of
    /// order, when one has fewer rows or columns than it should show, or when
    /// their pixel format is not one, the same for all, that `Strip.pixels`
    /// names.
    public init?(
        pixelWidth: Int,
        pixelHeight: Int,
        strips: [Strip],
        matrix: Matrix,
        timeStamp: UInt32,
        arrivalTime: TimeInterval,
        hostTime: HostTime? = nil
    ) {
        guard pixelWidth > 0, let first = strips.first, strips.count <= Self.maximumStripCount else { return nil }
        let format = CVPixelBufferGetPixelFormatType(first.pixels)
        switch format {
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: isFullRange = true
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange: isFullRange = false
        default: return nil
        }
        var next = 0
        for strip in strips {
            guard strip.firstRow == next, strip.rowCount > 0,
                  strip.rowCount <= CVPixelBufferGetHeight(strip.pixels),
                  pixelWidth <= CVPixelBufferGetWidth(strip.pixels),
                  CVPixelBufferGetPixelFormatType(strip.pixels) == format
            else { return nil }
            next += strip.rowCount
        }
        guard next == pixelHeight else { return nil }
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.strips = strips
        self.matrix = matrix
        self.timeStamp = timeStamp
        self.arrivalTime = arrivalTime
        self.hostTime = hostTime
    }
}
