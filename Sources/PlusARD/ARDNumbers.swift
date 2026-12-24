import Foundation

/// Every number of Apple's protocol that PlusARD uses, each with the section
/// of docs/protocol/ard.md it comes from. Nothing outside this file spells
/// one of them.
enum ARDNumbers {
    /// The greeting a Mac sends, and the 12 bytes PlusARD answers with
    /// (4.1).
    static let greeting: [UInt8] = Array("RFB 003.889\n".utf8)

    /// Login types (4.3).
    enum LoginType {
        /// SRP behind an RSA key (5).
        static let srp: UInt8 = 33
        /// Diffie-Hellman, then name and password encrypted: PlusRFB's (6.2).
        static let accountLogin: UInt8 = 30
        /// No login: RFB's None.
        static let none: UInt8 = 1
        /// The VNC password, which PlusARD never takes (4.5 rule 5).
        static let vncPassword: UInt8 = 2
    }

    /// The login envelope of 5.3.
    enum Envelope {
        /// Version and mark: `01 00`, ASCII `RSA1`.
        static let versionAndMark: [UInt8] = [0x01, 0x00, 0x52, 0x53, 0x41, 0x31]
        /// Kind 0 asks for the key (5.4); kind 2 carries the hello and our
        /// proof (5.5, 5.8).
        static let kindKeyRequest: UInt16 = 0
        static let kindLogin: UInt16 = 2
        /// The fields in front of the content, the first included.
        static let headerBytes = 14
    }

    /// Sizes of the login (5.5 to 5.10).
    enum Login {
        /// The hello's content: the encrypted block and zeros (5.5).
        static let helloContentBytes = 640
        /// What follows the inner part of our proof's message (5.8).
        static let proofFillerBytes = 384
        /// Our random block in the proof (5.8).
        static let randomBlockBytes = 16
        /// A SHA-512 digest: x, k, u, K and both proofs (5.7).
        static let digestBytes = 64
        /// The stretched password (5.7).
        static let stretchedBytes = 128
        /// a, our secret number (5.7).
        static let secretBytes = 64
        /// The login key: the first bytes of SHA-256 of K (5.10).
        static let loginKeyBytes = 16
        /// The colon in front of the stretched password in x (5.7).
        static let colon: UInt8 = 0x3a
        /// The last block of the Mac's proof frame (5.9).
        static let trailingNumberBytes = 4
        /// Bytes of the reply's field at offset 4 as it was seen (5.4).
        static let keyReplyMark: [UInt8] = [0x00, 0x01, 0x00, 0x00]
    }

    /// The generator (5.6).
    static let generator: UInt8 = 5

    /// The two items of the option text that name the arithmetic (5.6).
    static let optionItems = ["mda=SHA-512", "kdf=SALTED-SHA512-PBKDF2"]

    /// The SHA-256 digest of `prime` (5.6).
    static let primeDigest = "4ee95187682bcb230ad26a95205f6920e84708f6251b3894329b09ec23919e33"

    /// The 4,096-bit prime of RFC 5054's list, the one group PlusARD trusts,
    /// most significant byte first (5.6).
    static let prime: [UInt8] = bytes(fromHex: """
        ff ff ff ff ff ff ff ff c9 0f da a2 21 68 c2 34
        c4 c6 62 8b 80 dc 1c d1 29 02 4e 08 8a 67 cc 74
        02 0b be a6 3b 13 9b 22 51 4a 08 79 8e 34 04 dd
        ef 95 19 b3 cd 3a 43 1b 30 2b 0a 6d f2 5f 14 37
        4f e1 35 6d 6d 51 c2 45 e4 85 b5 76 62 5e 7e c6
        f4 4c 42 e9 a6 37 ed 6b 0b ff 5c b6 f4 06 b7 ed
        ee 38 6b fb 5a 89 9f a5 ae 9f 24 11 7c 4b 1f e6
        49 28 66 51 ec e4 5b 3d c2 00 7c b8 a1 63 bf 05
        98 da 48 36 1c 55 d3 9a 69 16 3f a8 fd 24 cf 5f
        83 65 5d 23 dc a3 ad 96 1c 62 f3 56 20 85 52 bb
        9e d5 29 07 70 96 96 6d 67 0c 35 4e 4a bc 98 04
        f1 74 6c 08 ca 18 21 7c 32 90 5e 46 2e 36 ce 3b
        e3 9e 77 2c 18 0e 86 03 9b 27 83 a2 ec 07 a2 8f
        b5 c5 5d f0 6f 4c 52 c9 de 2b cb f6 95 58 17 18
        39 95 49 7c ea 95 6a e5 15 d2 26 18 98 fa 05 10
        15 72 8e 5a 8a aa c4 2d ad 33 17 0d 04 50 7a 33
        a8 55 21 ab df 1c ba 64 ec fb 85 04 58 db ef 0a
        8a ea 71 57 5d 06 0c 7d b3 97 0f 85 a6 e1 e4 c7
        ab f5 ae 8c db 09 33 d7 1e 8c 94 e0 4a 25 61 9d
        ce e3 d2 26 1a d2 ee 6b f1 2f fa 06 d9 8a 08 64
        d8 76 02 73 3e c8 6a 64 52 1f 2b 18 17 7b 20 0c
        bb e1 17 57 7a 61 5d 6c 77 09 88 c0 ba d9 46 e2
        08 e2 4f a0 74 e5 ab 31 43 db 5b fc e0 fd 10 8e
        4b 82 d1 20 a9 21 08 01 1a 72 3c 12 a7 87 e6 d7
        88 71 9a 10 bd ba 5b 26 99 c3 27 18 6a f4 e2 3c
        1a 94 68 34 b6 15 0b da 25 83 e9 ca 2a d4 4c e8
        db bb c2 db 04 de 8e f9 2e 8e fc 14 1f be ca a6
        28 7c 59 47 4e 6b c0 5d 99 b2 96 4f a0 90 c3 a2
        23 3b a1 86 51 5b e7 ed 1f 61 29 70 ce e2 d7 af
        b8 1b dd 76 21 70 48 1c d0 06 91 27 d5 b0 5a a9
        93 b4 ea 98 8d 8f dd c1 86 ff b7 dc 90 a6 c0 8f
        4d f4 35 c9 34 06 31 99 ff ff ff ff ff ff ff ff
        """)

    /// ClientInit: share the Mac with other viewers (7.1).
    static let clientInit: UInt8 = 0xc1

    /// Message types (2.2, 7).
    enum Message {
        static let framebufferUpdate: UInt8 = 0
        /// The status notice, in the clear before the key change and in
        /// records after it (3.3, 10.5).
        static let statusNotice: UInt8 = 20
        static let encryption: UInt8 = 18
        static let controlMode: UInt8 = 10
        static let viewerDescription: UInt8 = 33
        /// The pasteboard data, from the Mac (16.4).
        static let pasteboard: UInt8 = 31
        /// Ours: the media offer (20.3). A message of this type from the
        /// Mac, which the notes expected as its answer and which has not
        /// been seen, ends with its record (20.7, 30 row 2).
        static let media: UInt8 = 28
        /// Ours: the display request (18.2).
        static let displayRequest: UInt8 = 29
        /// Ours: the host scale (17.3), automatic updates (11.2), the
        /// display choice (17.2), the clipboard watch (16.3).
        static let hostScale: UInt8 = 8
        static let automaticUpdates: UInt8 = 9
        static let displayChoice: UInt8 = 13
        static let clipboardWatch: UInt8 = 21
    }

    /// Encoding numbers (2.2).
    enum Encoding {
        static let raw: Int32 = 0
        static let copyRect: Int32 = 1
        /// The zlib picture (rfb.md 7.9).
        static let zlibPicture: Int32 = 6
        /// The key change (8.1).
        static let keyChange: Int32 = 1103
        static let zrle: Int32 = 16
        /// Apple's cursor shape (13.1) and the pointer's place (13.3).
        static let cursorShape: Int32 = 1104
        static let pointerPlace: Int32 = 1100
        /// The display layout (17.1).
        static let layout: Int32 = 1105
        /// The extra keysyms (14.3), the input source (14.4), the host
        /// model (10.6).
        static let extraKeysyms: Int32 = 1107
        static let inputSource: Int32 = 1109
        static let hostModel: Int32 = 1110
        /// The adaptive tiles, which come unasked (12.6).
        static let adaptiveTiles: Int32 = 1011
        /// The media announcement (20.1).
        static let mediaAnnouncement: Int32 = 1010
        /// Listed for the layout it brings, never read (3.4, 33.9).
        static let unread: Int32 = 1101
        /// RFB's: the cursor shape and DesktopSize (rfb.md 8.1, 8.2).
        static let rfbCursor: Int32 = -239
        static let desktopSize: Int32 = -223
    }

    /// What tells the packets of a media flow apart, in their first two
    /// bytes (21.1, 23.1).
    enum MediaType {
        static let version: UInt8 = 2
        static let picture: UInt8 = 100
        static let sound: UInt8 = 101
        /// The units of their time stamps in a second (23.1).
        static let pictureClock = 24_000.0
        static let soundClock = 48_000.0
        /// The samples of each channel in a packet of the sound, 10
        /// milliseconds, and the packet of silence that a Mac sends (28.1).
        static let soundFrames = 480
        static let silence: [UInt8] = [0x00, 0x68, 0x34, 0x00]
        /// Every picture is so many strips, each from a source of its own
        /// (24.2).
        static let strips = 4
        /// Apple's old request for a key picture, and the other reports.
        static func isReport(_ type: UInt8) -> Bool { type == 192 || (200...207).contains(type) }
    }

    /// The list of the basic session, the first step of the way back
    /// (29.3).
    static let basicEncodings: [Int32] = [6, 1, 0]

    /// The list of 12.1, which a Mac has been sent in two whole starts
    /// (34.5, "SetEncodings, ours").
    static let standardEncodings: [Int32] = [16, 6, 1, 0, 1104, 1100, 1105, 1109, 1107, 1110, -239, -223, 1101]

    /// The same behind 1010, for the list that goes out with the first media
    /// offer. Never before: a Mac sends no rectangle to a client that lists it
    /// (20.1, 29.5).
    static let videoEncodings: [Int32] = [Encoding.mediaAnnouncement] + standardEncodings

    /// The key change (8.1): an update of one rectangle with no size, the
    /// number at offset 16, the session key and the start block, each 16
    /// bytes encrypted.
    enum KeyChange {
        static let bytes = 52
        static let numberAt = 16
        static let sessionKeyAt = 20
        static let startBlockAt = 36
        /// The part after the rectangle's header.
        static let dataBytes = 36
    }

    /// Records (9.1).
    enum Record {
        /// The SHA-1 digest at the end of each.
        static let digestBytes = 20
        /// The two bytes of content size and the digest.
        static let overheadBytes = 22
        static let blockBytes = 16
        /// The largest content one record can hold.
        static let contentMaximum = 65_498
    }

    /// The media offer, and what the Mac says with encoding 1010 (20).
    enum MediaExchange {
        /// The version Apple's viewer was seen to send (20.4).
        static let offerVersion: UInt16 = 3
        /// The offer in front of its identifier (20.3).
        static let offerHeadBytes = 20
        static let identifierBytes = 16
        /// One media key (20.5): a master key and its salt (22.1).
        static let keyBytes = MediaProtection.masterKeyBytes + MediaProtection.masterSaltBytes
        /// The UDP ports, the same on both sides (21.1).
        static let ports = PerChannel<UInt16> { $0 == .picture ? 5_901 : 5_900 }
        /// The four bytes behind the length field of 1010: the ports a Mac
        /// names before any offer (20.1), and its answer to one, or its
        /// refusal (20.7).
        static let portsVersion: UInt32 = 0x0001_0001
        static let answerVersion: UInt32 = 0x0002_0002
        static let refusalVersion: UInt32 = 0x0003_0001
        /// Places in the data of 1010, its length field at 0.
        static let versionAt = 2
        static let soundPortAt = 10
        static let picturePortAt = 16
        static let optionsAt = 6
        static let blockLengthsAt = 10
        static let blocksAt = 20
        /// The packed part in a proposal's property list (20.6) and in an
        /// answer's (20.7), and what else is in an answer's.
        static let mediaBlobName = "avcMediaStreamNegotiatorMediaBlob"
        static let endpointInfoName = "avcMediaStreamOptionRemoteEndpointInfo"
        /// How a property list in Apple's binary form begins.
        static let listWord = Array("bplist00".utf8)
    }

    /// What our own proposals say (20.6). What the numbers without a name of
    /// their own mean is not known; they are those of Apple's viewer.
    enum Proposal {
        static let modeName = "avcMediaStreamNegotiatorMode"
        static let callName = "avcMediaStreamOptionCallID"
        static let soundMode = 8
        static let pictureMode = 7
        /// Where a message has its stream.
        static let soundField: UInt32 = 3
        static let pictureField: UInt32 = 5
        /// Which kinds of sound we take: a set of bits (28.4).
        static let soundBits: UInt32 = 7_807
        /// Which kinds of colour: full chroma (4:4:4) among them.
        static let colours: UInt32 = 255
        /// HEVC, behind its number, which is also its packets' type.
        static let codecKind: UInt32 = 14
        static let codecVariants: [UInt32] = [1, 2]
        static let codecVariantBits: UInt32 = 50_115
        /// Upper limits, each with what it is for, a set of bits. The first
        /// is the one that the Mac we know goes by.
        static let rates: [(bitsPerSecond: UInt32, use: UInt32)] = [
            (60_000_000, 262_144), (20_000_000, 98_304), (40_000_000, 12_288),
            (6_000_000, 131_072), (100_000_000, 1_048_576), (75_000_000, 524_288),
        ]
    }

    /// The display request (18.2).
    enum DisplayRequest {
        static let version: UInt16 = 1
        /// The free room for a name; its last byte is 0.
        static let nameBytes = 120
        /// One display's description without its modes, and one mode.
        static let descriptionBytes = 156
        static let modeBytes = 28
        /// Logical points to the inch, as Apple's viewer counts them, and
        /// the millimetres of one.
        static let pointsPerInch = 132.0
        static let millimetresPerInch = 25.4
    }

    /// The viewer description, as the table of 7.2 has Apple's viewer send
    /// it: data, so that E5 changes numbers and not code.
    enum ViewerDescription {
        static let version: UInt16 = 1
        static let program: UInt32 = 2
        static let programVersion: [UInt32] = [7, 1, 0]
        static let systemVersion: [UInt32] = [27, 2, 1]
        /// 256 bits, bit 0 the top bit of the first byte; the rest zero.
        static let bits: [UInt8] = [0xb0, 0x00, 0x0c, 0x03, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40]
        static let bitBytes = 32
    }

    /// The viewer description's 66 bytes (7.2, 34.5).
    static let viewerDescription: [UInt8] = {
        var body: [UInt8] = []
        append(ViewerDescription.version, to: &body)
        append(ViewerDescription.program, to: &body)
        for number in ViewerDescription.programVersion { append(number, to: &body) }
        for number in ViewerDescription.systemVersion { append(number, to: &body) }
        body += ViewerDescription.bits
        body += [UInt8](repeating: 0, count: ViewerDescription.bitBytes - ViewerDescription.bits.count)
        var message: [UInt8] = [Message.viewerDescription, 0]
        append(UInt16(body.count), to: &message)
        return message + body
    }()

    /// The encryption request and its follow-up (7.3).
    static let encryptionRequest: [UInt8] = [0x12, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01]
    static let encryptionFollowUp: [UInt8] = [0x12, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00]

    /// The control mode, always 1: a viewer that controls (7.4; design 3.1).
    static let controlMode: [UInt8] = [0x0a, 0x00, 0x00, 0x01]

    /// The protection of media packets (22).
    enum MediaProtection {
        /// The two parts of a 46-byte key (22.1).
        static let masterKeyBytes = 32
        static let masterSaltBytes = 14
        /// What the label is combined into, counted from the block's first
        /// byte (22.2).
        static let labelAt = 7
        /// The tag at the end of every packet (22.4, 22.6).
        static let tagBytes = 10
        /// A media packet's header without its optional parts (22.3).
        static let headerBytes = 12
        /// The part of a report packet that stays readable, and the word
        /// with its number behind it (22.6).
        static let reportHeadBytes = 8
        static let reportWordBytes = 4
        static let reportEncrypted: UInt32 = 1 << 31
    }

    /// The labels of the six keys made from one 46-byte key (22.2).
    enum MediaKeyLabel: UInt8, CaseIterable {
        case packetKey, packetTag, packetSalt
        case reportKey, reportTag, reportSalt

        var bytes: Int {
            switch self {
            case .packetKey, .reportKey: return 32
            case .packetTag, .reportTag: return 20
            case .packetSalt, .reportSalt: return 14
            }
        }
    }

    // MARK: Writing numbers

    static func append(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    static func append(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    /// Pairs of hexadecimal digits, anything else between them ignored.
    static func bytes(fromHex text: String) -> [UInt8] {
        var result: [UInt8] = []
        var high: UInt8?
        for scalar in text.unicodeScalars {
            guard let digit = UInt8(String(scalar), radix: 16) else { continue }
            if let first = high {
                result.append(first << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return result
    }
}
