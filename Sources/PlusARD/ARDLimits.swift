import Foundation

/// The bounds PlusARD sets on what a Mac sends and on what it sends itself:
/// the rows of docs/protocol/ard.md, section 32, that stages A1 and the
/// basic session reach, each with its row. The rows of rfb.md 19 that
/// ard.md 32 keeps hold through PlusRFB's `RFBLimits`.
///
/// `package` and a value, so that a test can lower a bound or, for the
/// small group of the vectors, trust another prime.
package struct ARDLimits: Sendable, Equatable {
    /// Row 2: the first field of the key reply.
    var keyReplyField: ClosedRange<Int> = 8...2_048
    /// Row 4: the RSA key the system accepts, in bits.
    var rsaKeyBits: ClosedRange<Int> = 2_048...4_096
    /// Row 5: the first field of a login frame.
    var loginFrameField: ClosedRange<Int> = 6...4_096
    /// Row 8: the one prime trusted, compared over all its bytes (5.6).
    var trustedPrime: [UInt8] = ARDNumbers.prime
    /// Row 9: g's block.
    var generatorBytes: ClosedRange<Int> = 1...512
    /// Row 10: the salt.
    var saltBytes: ClosedRange<Int> = 16...255
    /// Row 11: B's block; its value lies above 1 and below N less 1.
    var publicValueBytes: ClosedRange<Int> = 1...512
    /// Row 12: the rounds of the stretching.
    var rounds: ClosedRange<UInt64> = 1...5_000_000
    /// Row 13: the option text.
    var optionTextBytes = 1_024
    /// Row 15: status notices in the clear before the key change, and the
    /// bytes behind each one's length field.
    var clearNotices = 16
    var clearNoticeBytes = 256
    /// Row 17: a record's size, a multiple of 16.
    var recordSizes: ClosedRange<Int> = 32...65_520
    /// Row 20: the last counter a record is read under.
    var recordCounterMaximum: UInt32 = .max
    /// Row 75: the account name, in UTF-8 bytes, with no zero byte.
    var nameBytes: ClosedRange<Int> = 1...234
    /// Row 76: the password, in UTF-8 bytes, with no zero byte.
    var passwordBytes: ClosedRange<Int> = 1...1_024
    /// Row 77: the content of one of our records.
    var recordContentMaximum = 65_498
    /// Row 86: each proposal of a media offer.
    var mediaProposalBytes = 16 * 1_024
    /// Row 100: draws for a source identifier of ours.
    var sourceDraws = 8
    /// Row 53: a block of a media answer, a property list (465 bytes were
    /// seen) or a packed part alone, and the entries in a list.
    var mediaAnswerListBytes = 16 * 1_024
    var mediaAnswerListEntries = 64
    /// Row 55: the lowest port a Mac may name.
    var mediaPortMinimum = 1_024
    /// Section 18.4: the longer side of a display asked for, its pixels, and
    /// the modes in one request (five were seen).
    var displaySide = 3_840
    var displayPixels = 3_840 * 2_160
    var displayModes = 16
    /// Row 87: waiting for the key reply, and for the challenge.
    var answerWait: UInt64 = 5_000_000_000
    /// Row 87: waiting for what follows our proof, and for SecurityResult.
    var proofAnswerWait: UInt64 = 10_000_000_000
    /// Row 16: from our last clear byte to the whole key change.
    var keyChangeWait: UInt64 = 10_000_000_000
    /// Row 81: from the first request to the first picture.
    var firstPictureWait: UInt64 = 10_000_000_000
    /// Section 5.7: draws of a before one gives an A that does not begin
    /// with a zero byte.
    var secretDraws = 64
    /// Row 39: an unknown message that begins a record of at most this many
    /// bytes is skipped with its record (10.3 rule 1) ...
    var unknownMessageRecordBytes = 4_096
    /// ... and at most this many in a session (10.3 rule 4).
    var skippedMessages = 16
    /// Row 37: what a status notice's length can say; its first 4 bytes are
    /// kept.
    var noticeLengthMaximum = 65_535

    // MARK: Protected media packets (32.4)

    /// Row 56: a UDP packet, its tag included.
    var mediaPacketBytes = 9_216
    /// Row 60: tags computed for one media packet, the first with the
    /// rollover count that brings it nearest, the next with one more (22.5).
    var mediaPacketChecks = 2
    /// Rows 60 and 62: when this many packets of a source in a row are
    /// refused, the last of them is tried with so many counts in all; and
    /// after a search in vain so many have to be refused before the next
    /// (22.5).
    var refusalsBeforeSearch = 4
    var mediaPacketReach = 64
    var refusalsBetweenSearches = 64
    /// Rows 61 and 62: how far behind the newest of its source a packet may
    /// be, and how far ahead before what waits is thrown away.
    var mediaPacketWindow = 1_024
    /// Section 22.7: the last number a report of ours is sent with.
    var reportNumberMaximum: UInt32 = 0x7fff_ffff

    // MARK: The sockets of the media (32.4)

    /// Row 89: the room for packets that wait in a flow's socket, and the
    /// least that is asked for when the system refuses more.
    var flowBufferBytes = 4 * 1_024 * 1_024
    var flowBufferMinimum = 256 * 1_024
    /// Row 90: what is read before the rest of the queue has its turn.
    var flowReadings = 256
    var flowBytesRead = 512 * 1_024
    /// Row 91: from the first refused send on, on a flow that has heard nothing,
    /// and of each gap no more than `unattendedGap`.
    var flowRefusedWait: UInt64 = 5_000_000_000

    // MARK: The Standard session (32.2, 32.5)

    /// Rows 32 to 36 and 51: a unit of the layout, the extra keysyms, the
    /// input source, the model or the media announcement, its length field
    /// included.
    var extrasUnitMaximum = 65_537
    /// Row 32: displays kept from one layout.
    var displaysKept = 16
    /// Row 33: a layout whose length says less than this is dropped.
    var layoutLengthMinimum = 10
    /// Row 34: the input source's name, in bytes.
    var inputSourceNameKept = 1_024
    /// Row 35: extra keysyms kept.
    var keysymsKept = 16
    /// Row 36: the host model's name, in bytes.
    var modelNameKept = 256
    /// Rows 27 and 28: a cursor shape's side, and its compressed bytes,
    /// 10 a pixel and 1,024 more.
    var cursorSide = 1_024
    var cursorBytesPerPixel = 10
    var cursorSlack = 1_024
    /// Row 31: shapes kept by number, and their pixels together.
    var cursorShapesKept = 256
    var cursorShapeBytesKept = 32 * 1_024 * 1_024
    /// Design 4.6: a cursor unit above 4 MiB, its 8 bytes of head
    /// included, is read and dropped.
    var cursorUnitMaximum = 4 * 1_024 * 1_024 + 8
    /// Row 41: an unasked 1011's length, 8 bytes a pixel and 1,024 more,
    /// sides as row 22; three in a row with no picture between end the
    /// session.
    var adaptiveTilesBytesPerPixel = 8
    var adaptiveTilesSlack = 1_024
    var adaptiveTilesSide = 16_384
    var unreadInARow = 3
    /// Rows 43 and 44, design 2.5: the head of message 31 and at most this
    /// much of its compressed data are kept; a longer one is cut there
    /// and dropped by the decoder with a note.
    var pasteboardUnitBytes = 2 * 1_024 * 1_024
    /// Row 44: the size after decompression of message 31.
    var pasteboardUncompressedMaximum = 16 * 1_024 * 1_024
    /// Rows 46 to 49: items read, one name, other names of an item, the
    /// text handed on.
    var pasteboardItems = 64
    var pasteboardNameBytes = 1_024
    var pasteboardOtherNames = 64
    var clipboardTextBytes = 1_024 * 1_024
    /// 10.5: notice 11 with no layout within this time arms again.
    var sessionNoticeWait: UInt64 = 2_000_000_000
    /// 16.3 step 3: a notice 2 with no message 31 within this time is noted.
    var clipboardNoticeWait: UInt64 = 2_000_000_000
    /// Row 78: answers to layouts and DesktopSizes, at most four in a
    /// second; the fourth answer to the same layout with no picture
    /// between waits for a picture or for a second after the last.
    var armsPerSecond = 4
    var sameLayoutAnswered = 3
    var armSpacing: UInt64 = 1_000_000_000
    /// Row 80: a layout after a display choice, or a layout or DesktopSize
    /// after a host scale.
    var displayAnswerWait: UInt64 = 3_000_000_000
    /// Rows 80 and 88: a layout after a display request, for which the Mac
    /// first makes the display; also the first one of a session.
    var displayRequestWait: UInt64 = 5_000_000_000
    /// Row 88: the first layout after the follow-up, in a session that began
    /// without a display request.
    var firstLayoutWait: UInt64 = 1_000_000_000
    /// 11.3: after the first picture, an arm without a picture for this
    /// long is sent again, and after as long again the session ends.
    var armWatchdog: UInt64 = 10_000_000_000

    // MARK: Packets, strips and pictures (32.4)

    /// Row 56: the smallest packet: the header, 1 byte of content and the tag.
    var mediaPacketMinimum = 23
    /// Row 58: sources of the picture and of the sound in one set of keys.
    var videoSources = 8
    var soundSources = 2
    /// Row 63: the wait for a late packet; packets that wait behind a hole,
    /// all sources together; how long a line may be silent before an
    /// unfinished picture is given up; and the most it gets in all.
    var latePacketWait: UInt64 = 50_000_000
    var packetsWaiting = 4_096
    var packetBytesWaiting = 8 * 1_024 * 1_024
    var silentLineWait: UInt64 = 200_000_000
    var unfinishedWait: UInt64 = 2_000_000_000
    /// Row 64: a unit put together from pieces.
    var videoUnitBytes = 4 * 1_024 * 1_024
    /// Row 65: one picture of one strip, and all that is unfinished or waits
    /// for its turn.
    var stripUnits = 64
    var stripBytes = 4 * 1_024 * 1_024
    var picturesUnfinished = 8
    var unfinishedBytes = 16 * 1_024 * 1_024
    /// Row 113: pictures in a row of which the Mac left out the same strip; and
    /// the wait for a source that has been left out of the picture before.
    var picturesCut = 60
    var quietSourceWait: UInt64 = 10_000_000
    /// Row 73: a datagram with reports, and the blocks in it.
    var reportBytes = 1_500
    var reportBlocks = 32

    // MARK: The sound (32.4)

    /// Row 72: how long ago a packet may have come when its turn is here. In
    /// the app's buffer `RemoteSoundBuffer` keeps the same bound.
    var soundAge: UInt64 = 200_000_000
    /// Row 107: the wait for a late packet of the sound, and the frames that
    /// have to be in the app's buffer for so long.
    var lateSoundWait: UInt64 = 20_000_000
    var lateSoundLevel = 960
    /// Row 108: packets that wait for the sound's own queue, and as many
    /// behind a hole.
    var soundPacketsWaiting = 64
    /// Row 109: lost packets in a row for which something is heard: from the
    /// decoder's own making, and in all.
    var soundPacketsConcealed = 2
    var soundPacketsMadeUp = 20
    /// Row 110: packets that the decoder refuses, with never as many packets of
    /// sound in a row between them that it reads.
    var soundPacketsRefused = 100
    /// Row 111: the frames that gather in the app's buffer before the first
    /// one is heard; what they grow by each time it runs dry, and fall by when
    /// it has not for so long.
    var soundTarget: ClosedRange<Int> = 1_920...5_760
    var soundTargetRise = 960
    var soundTargetFall = 480
    var soundCalmWait: UInt64 = 30_000_000_000
    /// Row 112: for how long the lowest level of the buffer is looked for; so
    /// many frames above what has to gather is too much, and then one packet
    /// in so many is left out. Too little is less than `lateSoundLevel` and
    /// one packet.
    var soundLevelWait: UInt64 = 1_000_000_000
    var soundExcess = 960
    var soundLeftOutSpacing = 5

    // MARK: The receiver of the media (32.4)

    /// Row 84: from one request for a key picture to the next at the least.
    var keyRequestSpacing: UInt64 = 250_000_000
    /// Row 92: the same while a request is out and nothing of its answer has
    /// come.
    var keyRequestRepeat: UInt64 = 700_000_000
    /// Section 26.3, item 3: from the first request on, until the other form
    /// is sent.
    var keyRequestFormWait: UInt64 = 1_000_000_000
    /// Row 85: from one report on a flow to the next.
    var reportSpacing: UInt64 = 1_000_000_000
    /// Section 21.2, item 4: from the media answer on, until a flow of which
    /// nothing has come is opened from our side, and between two tries.
    var openingWait: UInt64 = 1_000_000_000
    var openingSpacing: UInt64 = 2_000_000_000
    /// Section 29.4: the media answer; the first packet after it that passes
    /// its check; and the longest silence after that.
    var mediaAnswerWait: UInt64 = 10_000_000_000
    var firstMediaPacketWait: UInt64 = 10_000_000_000
    var mediaSilenceWait: UInt64 = 5_000_000_000
    /// Row 101: two signs of life on the main connection count as two when so
    /// much lies between them, and so long behind the second one the media
    /// still have to come.
    var lifeSignSpacing: UInt64 = 1_000_000_000
    var lifeSignWait: UInt64 = 2_000_000_000
    /// Row 102: after so much video a Mac that has given none gives none. Two
    /// were due by then.
    var firstLifeSignsWait: UInt64 = 6_000_000_000
    /// Row 103: behind `mediaSilenceWait` the network may be gone for so long.
    /// A main connection without a network ends before that.
    var networkGapWait: UInt64 = 55_000_000_000
    /// Row 104: the video was away for so long. For as long behind it the end of
    /// the main connection is nobody's wish.
    var lull: UInt64 = 10_000_000_000
    /// Row 105: during video the client says something on the main connection so
    /// often.
    var clientWordSpacing: UInt64 = 20_000_000_000
    /// Row 106: from a display that wakes to the Mac's word that it waits for an
    /// offer.
    var displayWakeWait: UInt64 = 3_000_000_000
    /// Section 29.4 and row 74: from the first packet to the first whole
    /// picture, and from an offer for another size to the first one of it.
    var firstVideoPictureWait: UInt64 = 10_000_000_000
    /// Row 68, seen from the packets: they come, something is missing, and no
    /// picture can be shown.
    var noPictureWait: UInt64 = 10_000_000_000
    /// Row 96: the same for the picture's flow alone. Row 97: a key picture
    /// that is needed, and no packet of one comes.
    var pictureSilenceWait: UInt64 = 10_000_000_000
    var keyPictureWait: UInt64 = 10_000_000_000
    /// Row 71: a packet of the sound.
    var soundPacketBytes = 2_048
    /// Row 79: from one display request to the next.
    var displayRequestSpacing: UInt64 = 500_000_000
    /// Row 54: answers beyond one for each offer.
    var mediaAnswersBeyond = 4
    /// Row 70: offers for a new size.
    var mediaRoundSpacing: UInt64 = 1_000_000_000
    var mediaRoundsPerMinute = 10
    /// Row 98: after video, from a try to connect that did not reach the Mac
    /// to the next one. How long there are tries follows from `RFBLimits`.
    var videoReturnPause: UInt64 = 2_000_000_000
    /// Row 99: video that ran for so long and stopped may be offered again.
    var videoThatWorked: UInt64 = 60_000_000_000
    /// Row 114: the lower limit of the picture, in bits a second.
    var lowPictureBits: UInt32 = 8_000_000
    /// Row 115: a second in which so many packets were lost is a crowded one, and
    /// so many of those among the last seconds bring the lower limit. The first
    /// seconds of a video do not count.
    var crowdedSecondPackets = 100
    var crowdedSeconds = 2
    var crowdedSecondsWatched = 30
    var rateSecondsToSettle = 2
    /// Row 93: of a gap in which the receiver did not run at most so much
    /// counts for the waits of 29.4.
    var unattendedGap: UInt64 = 1_000_000_000

    // MARK: Decoding video (32.4)

    /// Row 66: a parameter set, and how many are kept or come with one strip.
    var parameterSetBytes = 4_096
    var parameterSetsKept = 16
    /// Row 116: how much of a strip is looked at for its head.
    var stripHeadBytes = 256
    /// Row 67: how many rows a strip may have beyond its part of the
    /// picture.
    var stripPaddingRows = 64
    /// Row 68: decoder errors in a row without one whole picture, and the same
    /// before the first one of a size. Of a gap between two strips at most
    /// `troubleGap` counts.
    var undecodedWait: UInt64 = 2_000_000_000
    var undecodedFirstWait: UInt64 = 5_000_000_000
    var troubleGap: UInt64 = 250_000_000
    /// Row 69: strips in the decoder at a time, and what waits for it: how many,
    /// how large they are together, and for how long the first one has.
    var stripsInDecoder = 8
    var stripsWaiting = 512
    var stripBytesWaiting = 16 * 1_024 * 1_024
    var stripWait: UInt64 = 1_000_000_000
    /// Section 25.4: a new decoder session after the last one at the
    /// earliest, and how many are tried when the decoder is not available.
    var decoderSessionSpacing: UInt64 = 250_000_000
    var unavailableDecoderTries = 2
    /// Section 25.2: how long the decoder has for the probe's picture.
    var decoderProbeWait: UInt64 = 2_000_000_000

    package static let standard = ARDLimits()
}
