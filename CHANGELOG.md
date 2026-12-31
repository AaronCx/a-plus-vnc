# Changelog

Changes to the package's public API and behaviour, newest first. Before
version 1.0 the public API can change with any version, and each change is
listed here.

## 0.3.2 (2026-12-31)

- `PlusARD`: when the network loses too much of a High Performance video, the
  client asks the Mac for a lower bit rate by itself: 8 Mbit/s at most, where a
  Mac was seen to aim at 21. It does so in the running video, with one more offer,
  after two seconds within 30 in which 100 packets or more were lost. One Mac was
  asked in three runs and took it each time, within 0.14 seconds. The picture is
  coarser while it moves. If the Mac
  refuses the offer or passes it over, the client goes on with the video there is,
  for as long as the Mac sends it; one that takes it late is followed, however
  late. The lower limit stays for the rest of the connection, and for those that
  the same `PlusARDBackend` makes after it, unless the Mac refused it; a new
  backend begins with the usual limit. What follows when a Mac does not take the
  offer or takes it late was tried only with a Mac that the tests play
  (`docs/protocol/ard.md` 26.4, 29.5 and 33.19).
- `RemoteCore`: `RemoteVideoStats.isRateLowered` says that it is so. The new
  parameter of the initialiser is false by default. The diagnostic `media.rate`
  says when the lower limit was asked for, taken or refused.
- `PlusARD`: when a packet of a High Performance video is lost, the parts of the
  picture that are not concerned go on. Before, nothing new was shown until the
  key picture had come that is asked for then. Now only what is made from the lost
  strip stands still until it comes; the client reads that from the strips
  themselves. Only at the beginning of a video, also of the one with the lower
  limit, everything waits for a first whole picture. With a limit of 8 Mbit/s and
  one packet of 500 thrown away on purpose, a trial version showed 48 to 49
  pictures a second of a Mac's, in place of 40 to 42; with more than a thousand
  lost at once it made no difference. Key pictures are asked for as before, and a
  video that brings no whole picture any more ends after the same time, which
  begins anew when the Mac takes the lower limit. If a device's decoder refuses a
  strip behind a loss, the client goes back
  to the earlier way for the rest of the connection, and the diagnostic
  `media.loss` says so. No phone has been tried yet (`docs/protocol/ard.md` 24.2,
  26.3 and 33.20).
- `RemoteCore`: `RemoteVideoStats.picturesPatched` counts the pictures that were
  shown with old rows because of a loss. The new parameter of the initialiser is
  0 by default. `picturesCut` still counts only those of which the Mac left a
  part out with nothing lost.

## 0.3.1 (2026-12-24)

- `PlusARD`: when a Mac leaves out strips of a picture, as it does when much
  changes at once, the client shows the picture with the old rows there and goes
  on. Before, it took that for a loss: it showed nothing until a key picture had
  come, and that many times larger picture could bring the next strips left out.
  0.3.0 said that nothing behind such a strip can be decoded. That was wrong
  (`docs/protocol/ard.md` 24.2 and 33.18). Lost packets are asked for as before.
  Only when whole strips are lost in more than three pictures in a row, while
  the others come, is it later: once their source speaks again, or when the
  decoder refuses a strip.
- `RemoteCore`: `RemoteVideoStats.picturesCut` counts those pictures. The new
  parameter of the initialiser is 0 by default.
  `RemoteVideoStats.KeyPictureReason.partLeftOut` now means that the same part
  was left out for a second. The video goes on while that is asked for, and ends
  if it brings nothing in ten seconds.
- `PlusARD`: a request for a key picture that went out in a pause of the line is
  repeated in time when another pause follows at once. It waited up to two
  seconds.

## 0.3.0 (2026-12-24)

- `RemoteCore`: `RemoteVideoPicture.hostTime`, a
  `RemoteVideoPicture.HostTime`, says when the host took a picture, in seconds
  on the host's own clock, without a wrap. With it a sink can show pictures as
  evenly as the host took them, however unevenly they arrived. Its `stream`
  tells one count from the next. The new parameter of the initialiser is nil by
  default, and `PlusARD` sets it.
- `PlusARD`: on a weak wireless network, where nothing comes for a tenth of a
  second or more and then everything at once, the client does not take the pause
  for a loss any more. It waits while neither picture nor sound comes, for two
  seconds at the most, and decodes what comes at once behind it, where it threw
  away what was more than 16 pictures. Before, such a pause in a key picture
  brought a request for another one, three times a second without an end, though
  no packet was lost. A loss is asked for as soon as before. A request that goes
  out in such a pause is repeated only when the Mac has had its time for an
  answer behind the pause.
  What stays is a key picture for each strip that the Mac itself leaves out. It
  does that on such a network, without a lost packet, up to three times a
  second in one session. It has encoded such a strip, so nothing behind it can
  be decoded (`docs/protocol/ard.md` 24.2 and 33.17).
- `RemoteCore`: figures of a video that runs, once a second, for a diagnostics
  overlay: `RemoteVideoStats`, with the packets lost, the key pictures asked for
  by reason and those that came, the jitter, and the longest silence of the
  line. They come as `RemoteStatsSink.backendDidMeasureVideo(_:)`, which has a
  default implementation. `PlusARD` sends them in High Performance.
- `PlusARD`: the jitter in the client's reports begins anew when the time stamps
  jump. A jump was taken for lateness, and a Mac was told of hours of it.
- `RemoteCore`: a way for the host's sound. `RemoteSoundBuffer` stands between
  a backend, which writes, and the app's audio thread, which reads without a
  lock and without allocating. `RemoteDesktopBackend.sound` is where the owner
  puts one, nil at first and with a default implementation, so a backend
  written before compiles and behaves as it did.
  `RemoteBackendCapabilities.sound` says that sound arrives there. The package
  never plays anything itself.
- `PlusARD`: the Mac's sound in High Performance. `PlusARDBackend.sound` takes
  the owner's buffer, at any time and for every connection the object makes, and
  `capabilities` has `sound` while the video is on the screen. The client
  decodes the Mac's AAC Enhanced Low Delay with the system's decoder, fills lost
  packets so that they do not click, and evens out the two clocks. Without a
  buffer nothing is decoded, as before. Sound that cannot be decoded is told
  with a mode notice, "The Mac's sound cannot be played", and the video goes on.
  A tone played on a Mac came out as it went in; nobody has listened to it on
  a phone yet (`docs/protocol/ard.md` 28).

## 0.2.0 (2026-12-23)

- `RemoteCore`: a second kind of picture beside the frame surface, for hosts
  that send their screen as video: `RemoteVideoPicture` with its `Strip` and
  `Matrix`. `RemoteFrameSink` has three new members for it, `canShowVideo`,
  `videoPictureDidArrive(_:source:)` and `videoDidEnd(source:)`, all with
  default implementations, so a sink written before compiles and behaves as
  it did.
- `PlusARD`: `PlusARDConfiguration.highPerformance`, off by default, for
  Apple's High Performance mode: the Mac's screen as video over UDP. The
  session begins in Standard mode and goes over when the first whole picture of
  the video is there. When the Mac refuses, or video does not start, stops or
  cannot be read, the client goes back to Standard mode by itself. Once it has
  offered video it does so with a new connection, for which it goes on trying
  for about 45 seconds while the Mac cannot be reached, without the time in
  which the app does not run. Video that had run for a minute and stopped is
  offered again. Time in which the app did not run is no reason to end it, and
  neither is a display of the Mac's that sleeps or a gap in the network: the
  session waits with its last picture. It waits through a gap for as long as the
  main connection lasts, which is about 45 seconds, and for a minute at the
  most; the longest one tried with a real Mac had 40.
  If the Mac gave the connection up during a pause of the app, the client
  connects again. What the client proposes to the Mac it makes itself, from
  fixed numbers and random identifiers; nothing in it tells the device, its
  system, the program or the time. Sound is not played. It has run for minutes
  with one real Mac, on one network, and never yet on a phone: the README,
  "High Performance", says how far that goes (`docs/protocol/ard.md` 20.6,
  29.4, 29.5 and 33.16).
- `RemoteCore`: `RemoteSessionMode.videoFailure`, a
  `RemoteSessionMode.VideoFailure`, says why a session shows no video although
  it was asked for, beside the sentence in `notice`. The new parameter of the
  initialiser is nil by default.
- `RemoteCore`: a backend that connects again by itself after video calls
  `attach(source:)` for the new connection without a `detach` of the old one,
  and no `framebufferUpdateDidEnd(source:)` before that connection has drawn
  something, so that the last picture stays. A sink that shows no video never
  sees it.
- `PlusRFB` and `PlusARD`: a new connection to a Mac begins 1.2 seconds after
  the last session with it at the earliest, where it was 1 second. A Mac was
  seen to need up to a second to clean up after a session with video, and to
  refuse everybody for 15 seconds when the next connection came during that
  (`docs/protocol/ard.md` 33.16).
- `PlusRFB` and `PlusARD`: a network that breaks during the login is reported as
  such, with the category `connection`. It was taken for a close by the host,
  and so for a refused account or password.
- `PlusRFB` and `PlusARD`: a `disconnect()` that meets a failure on its way ends
  with `.disconnected(nil)`, as `RemoteConnectionState` says, and not with that
  failure's error.
- `PlusRFB` and `PlusARD`: when a session that was up is followed by several
  attempts to connect again, the owner hears `.connecting` once, before the
  first of them. It heard it before each one.
- `PlusARD`: a login that runs out of time is no longer taken for a session that
  ended, when there was one before it or the Mac had proved itself. Without the
  Mac's proof in that login it ends with its own error, and
  `offersUnencryptedRetry` is false. Behind the proof the login is made once
  more. Both went on with the basic session, or ended with "This Mac's encrypted
  session could not be kept going." and `offersUnencryptedRetry`.
- `PlusARD`: a Mac that sends the same status notice again and again makes the
  client keep one timer for it, and no longer one for each.

## 0.1.1 (2026-12-22)

- `PlusRFB`: the picture of a Mac froze for good behind a link slower than the
  Mac's pictures. A Mac is now asked for the next update when the one before
  has been read to its last byte. Before, the request left at the update's
  header, reached the Mac before it was done with that update, and seems to
  have been lost there: the client waited for the Mac and the Mac for the
  client. Seen on one Mac with plain VNC, in runs of 8 to 24 seconds, the slow
  ones through a proxy that took 2 to 5 seconds for a picture: the old client
  stood still after 2 updates, the new one went on as long as the Mac's
  display was on. A real Wi-Fi link has not been tried. It costs a round trip
  for each update, a tenth of the updates at most over a fast link. Every
  other host is still asked at the header. The basic session of `PlusARD`,
  which asks a Mac in the same way, changes with it, and went on too in two
  runs of 14 seconds; Standard mode, where the Mac sends by itself, does not
  (`docs/protocol/rfb.md` 13.3 and 18.9).
- `PlusRFB`, and the basic session of `PlusARD`: when the host has sent no
  byte for 1 second, the incremental request goes out again, then after 2, 4,
  8 and 16 seconds more and every 30 seconds after that. While the picture of
  a request for everything is awaited, that request goes out again in its
  place, first after 5 seconds. A byte from the host makes the wait short
  again, and a key, the pointer or clipboard text sends the request at once
  when the silence has lasted the first wait. A still screen costs 5 requests
  of 10 bytes in its first minute and 2 in each one after it
  (`docs/protocol/rfb.md` 13.4 and 19, row 39).
- The basic session of `PlusARD`: after a rectangle it could not read it asks
  for everything again. When the limit on requests, or a decoder that was
  behind, held the update's request back at that moment, no request ever left
  again, and the picture froze (`docs/protocol/rfb.md` 13.3, rule 4).

## 0.1.0 (2026-12-21)

The first release. The entries below were written while the package grew
inside a+Terminal, so "before" means an earlier state of that repository.

- `PlusRFB` and `PlusARD`: a new connection to a Mac, as after a change of
  quality, begins 1 second after the last session with it at the earliest.
  Before, it was made at once; a Mac could greet it, hang up, and give no
  greeting for 7 seconds or more (`docs/protocol/ard.md` 33.10).
- `PlusARD`: the mode's notice for a computer that did not answer as a Mac
  does says that the password may go to it.
- `PlusRFB` and `PlusARD`: a host that closes with nothing sent but its
  greeting is tried again like one that sends nothing. Before, the
  connection ended with "The host closed the connection while choosing a
  sign-in method."
- `PlusRFB` and `PlusARD`: no new try of a host that closes before its first
  byte begins later than 20 seconds after the first one. Before, a host that
  takes its time to close was waited for up to five times 20 seconds. That
  holds when the app sleeps during a wait, too.
- `PlusRFB` and `PlusARD`: a host that resets the connection before its first
  byte is tried again like one that closes it. Before, it ended the
  connection at once with "Connection reset by peer".
- `PlusRFB` and `PlusARD`: of several events sent right before
  `disconnect()`, such as the releases of three held keys, all are sent
  before the connection closes. Before, those that still waited for an
  earlier write were dropped. A host that does not read for a second can
  still miss them.
- `PlusARD`: `chooseDisplay(nil)` on a Mac whose displays together are too
  large shows the main display again, with the notice that says so, every time
  it is chosen. Before, the session ended and took the way back when the main
  display had been asked for once already, as it has when the displays were
  too large at the start.
- `PlusARD`: a Mac whose displays together are too large comes up with its
  main display alone also when it repeats the layout of all of them before it
  has read the choice, as a Mac does at the start; before, the session took
  the way back. While the main display is awaited, none of the start's own
  waits arms the session in the old size, and a choice of all displays that
  turned out too large is no longer called unanswered.
- `PlusRFB` and `PlusARD`: a press made while a new attempt is under way,
  which is dropped, is no longer remembered as held: a wheel step after the
  attempt's `.connected` pressed a button the host never saw go down.
- `PlusRFB` and `PlusARD`: a host that closes before its first byte is tried
  again after 1, 2, 4 and 6 seconds (`docs/protocol/rfb.md` 19, row 37;
  `docs/protocol/ard.md` 33.10). It counts as no login and uses up no retry
  and no way back; the state stays `.connecting`; the mode's notice says
  "the host closed the connection before it answered; trying again", and the
  mode comes again without it before `.connected`, also from
  `PlusRFBBackend`, which reported no mode before. `disconnect()` ends the
  wait at once. After the last try the error is "... closed the connection
  each time before it answered. Try again in a moment.", without
  `offersUnencryptedRetry`.
- `PlusRFB` and `PlusARD`: `disconnect()` ends an open connection in order
  (`docs/protocol/rfb.md` 19, row 36). What went out just before it, the
  release of a held key for one, reaches the host, which then reads the end
  of the stream; before, those bytes were lost, and a host that was still
  sending could see the connection reset. The owner hears `.disconnected`
  as soon as before.
- `PlusRFB` and `PlusARD`: a connection that closes, by `disconnect()` or
  for a failure, wipes the secrets of its login at once (the password that
  waits for the Mac's challenge among them), not when the backend lets go
  of the connection; and a login that is let go of wipes that password too.
- `PlusARD`: a connection the network breaks after the login and before
  `.connected` ends without `offersUnencryptedRetry` (design 4.12), as it
  does after `.connected`.
- `PlusARD`: a hidden cursor shape (no size) with data still feeds that
  data through the shapes' shared zlib stream, so the shapes after it are
  read; before, they were dropped and the session took the way back.
- `PlusARD`: the cursor's shapes are drawn at the host scale of the layout
  before them on the wire; a shape that came before a display choice or a
  change of scale is no longer drawn at the new scale.
- `PlusARD`: the choice of the main display alone, made when the layout of
  all displays is too large, waits 3 seconds for a layout that fits, as the
  owner's own choice does; without one the session ends as for a layout too
  large a second time, and takes the way back.
- `PlusRFB` and `PlusARD`: a new attempt (Standard's way back, or a
  retry) forgets the buttons the last one held, so a wheel step after it no
  longer presses a button the host never saw go down.
- `PlusARD`: the way back (design 4.12). When Standard mode ends for a
  reason of `docs/protocol/ard.md` 10 to 18 (something it cannot read, a
  limit, no first picture, the watchdog) and not for the network's, the
  backend makes one more login of type 33 for the basic session, still
  encrypted, announced with the mode "Standard (basic)" and the notice
  "Standard (basic): this Mac sent something this app could not read"; at
  most once per backend, never with `mode: .standard`, and its end has the
  offer. A notice 11 with no layout within 2 seconds arms again (10.5);
  unknown notices, the host scale's answer and every unread rectangle with
  its header are noted for the overlay.
- `PlusARD`: `PlusARDBackend.chooseDisplay(_:)` and `.displayChoice`
  (`docs/protocol/ard.md` 17.2; design 4.3). The capability is granted once
  the Mac has sent its display layout; the layout's displays reach
  `backend(_:didUpdateDisplays:current:)`. A choice that changes something
  sends the display choice and waits 3 seconds for its layout, else the
  mode's notice says "The Mac did not switch displays" and the session
  keeps what it shows. `PlusRFB`: the session driver may answer an owner's
  request (`OwnerRequest`); PlusRFB's own sessions answer none, so
  `PlusRFBBackend` still returns false.
- `PlusARD`: the Mac's clipboard in Standard mode, only with
  `clipboard: .fromMac` (`docs/protocol/ard.md` 16.3, 16.4). The clipboard
  watch goes out before the first request, `.clipboardReceive` is granted
  while connected, and message 31 is decompressed in a stream of its own
  within rows 43 to 50; the first UTF-8 text, else the first UTF-16 text,
  of at most 1 MiB reaches `backend(_:didReceiveClipboard:)` when it differs
  from the last one. With `.off` no watch is sent and message 31 is read
  only to stay in step. A notice 2 with no message 31 within 2 seconds is
  noted. PlusARD never sends the phone's clipboard: `sendClipboard` keeps
  its default and `.clipboardSend` is never granted.
- `PlusRFB` and `PlusARD`: input (keys, the pointer, the wheel) is dropped
  until the attempt in hand has reported `.connected`, and again from a
  retry until its own `.connected`, as the interface promises; a retry
  forgets the pointer space. In Standard mode each key event and each
  pointer event is a record of its own, Option and Command go to a Mac as
  Meta and Hyper (`docs/protocol/ard.md` 14.2), and positions are mapped
  into the layout's logical size (15.2).
- `PlusARD`: the pointer in Standard mode (`docs/protocol/ard.md` 13).
  Apple's cursor shapes (1104) reach `backend(_:didUpdateCursorShape:hotspot:)`
  with their colours taken as multiplied by their opacity, kept by number
  (256 shapes, 32 MiB) so that a Mac can go back to one, drawn smaller with
  the host scale (each 2 by 2 block averaged at one half), and hidden when
  a shape has no size or no opacity. A rectangle 1100 inside the
  framebuffer reaches `backend(_:didMovePointerTo:)`.
- `PlusARD`: Standard mode (`docs/protocol/ard.md` 3.4, 11, 17). An
  encrypted attempt now lists the 13 encodings of 12.1, starts with the
  choice of all displays, our pixel format and the list once more, takes
  the main display alone when the first layout names several, asks for the
  host scale 1/scale on a Retina display unless the quality is `sharp`,
  and arms automatic updates only once the size has settled, before it
  reports `.connected`. Every later layout and DesktopSize arms again
  under a brake that holds an answer and never drops it, a watchdog sends
  an arm once more after 10 seconds without a picture, and three
  rectangles in a row that cannot be read end the session.
  `mode: .standardBasic` keeps the basic session; the mode line says
  "Standard".
- `PlusARD`: the first public API. `PlusARDBackend` and
  `PlusARDConfiguration` (with its `Quality`, `Clipboard`, `Mode`,
  `UnencryptedFallback` and `HostRecord`): stage A1 of our own Apple Screen
  Sharing client and its basic session. It signs in with login type 33
  (SRP behind the Mac's RSA key, `docs/protocol/ard.md` 5), checks the
  Mac's proof in full before anything after it is trusted, reports the
  proof at once through `hostRecord` and `onHostRecordChange`, and runs the
  session in Apple's encrypted records (9) with the list 6, 1 and 0, one
  request for everything and then requests (29.3 step 1). Its attempt
  policy follows the design's table: at most three logins in one
  `connect()`, each announced with a mode; plain VNC by itself only on a
  Mac that never proved itself and before our proof has gone out; a
  refusal never tried again under another login; and
  `RemoteBackendError.offersUnencryptedRetry` set only where an
  unencrypted session may be offered to the person. It never sends the
  phone's clipboard. Not yet: Standard mode (moving pictures, the cursor,
  displays, the Mac's clipboard).
- `RemoteCore`: what a backend that can run more than one kind of session,
  or show one of several displays, needs to say, all of it additive with
  defaults, so that every existing backend, delegate and sink compiles and
  behaves as before. `RemoteSessionMode` and the delegate's
  `backend(_:didChangeMode:)`; `RemoteDisplay`, the delegate's
  `backend(_:didUpdateDisplays:current:)`, the backend's
  `chooseDisplay(_:)` (false by default) and the capability
  `displayChoice`; `RemoteDiagnostic` and the stats sink's
  `backendDidNote(_:)`; and `RemoteBackendError.offersUnencryptedRetry`,
  false unless the new last parameter of its initialiser says otherwise.
  No backend in the package uses any of it yet.
- `RemoteCredentialRequest.Form.password` is documented as a request for a
  password made for remote access alone; an owner that holds only an account's
  password answers with nil. The message of a request that got no password is
  now "This host asks for a VNC password, and none was given
  for it.".
- The package has a repository of its own, https://github.com/AaronCx/a-plus-vnc,
  split from a+Terminal's with its history. Package, products and modules
  keep their names. Numbers of pull requests in the older commits belong to
  a+Terminal's repository and are written so.
- `PlusRFB`: the account login of a Mac, security type 30
  (`docs/protocol/rfb.md` 15). The client now takes None, then type 30, then
  the VNC password; a host that offers type 30 is never answered with the VNC
  password. It reads the generator and the key size, refuses a key size
  outside 16 to 512 bytes before the prime is read, checks the prime and the
  host's value, and only then asks the delegate for a name and a password
  (`usernameAndPassword`); a password alone, no answer, or a name or a
  password of more than 63 UTF-8 bytes or with a zero byte in it ends the
  connection as an authentication failure before anything is sent. With no
  answer the sentence is "This host asks for an account name and a password,
  and they are not both saved for it.", which holds also for an owner that has
  a password and no name; for the VNC password it stays "No password is saved
  for this host." The arithmetic is `BigUInt`'s and runs on the connection's
  reading queue, where `disconnect()` stops it within one window of the
  exponent; its time does not count against the handshake's 20 seconds. The
  login is sent in a turn of its own after the computation, so that a host
  that closed meanwhile is reported as closed while waiting for the password,
  not as having refused it, and is sent nothing more. MD5 is CryptoKit's, AES
  and the random bytes are CommonCrypto's. Wiped after use: the name, the
  password, the private value, the secret, the client's own copy of the key
  and the plain block; the digest CryptoKit returns, which is the key as well,
  cannot be overwritten and is not. The private value is drawn again while a
  value it gives begins with a zero byte, up to 3 times, so that the two open
  questions of the specification about padding cannot matter; the limit also
  bounds what a host can make a login cost, since its values can make nearly
  every draw begin with zero: 8 powers where an ordinary login does 2. Tested
  against the worked example of the notes byte for byte, both ends in the
  tests, every refusal, through the whole client, by fuzzing (the handshake
  target takes the login; a new target, `login-values`, reads its values at
  their edges), and against a Mac played by the tests over loopback. One
  real Mac (macOS 27.3) has accepted every login (`docs/protocol/rfb.md`
  18.8). `LiveMacLoginTests` is the test for that, run by hand with a forward
  and an owner-only login file, and skipped otherwise.
- `PlusRFB`: `BigUInt`, our own small unsigned integer for the account login
  of a Mac (`docs/protocol/rfb.md` 15), `package` and not public. It reads
  and writes numbers of up to 512 bytes, compares them, and raises one to a
  power modulo an odd number by Montgomery's method with a fixed window of 4
  bits, reading the table under a mask; no division, no unsafe flag. A value
  never shows its digits, and `wipe()` overwrites it where it lies. Checked
  against Python's integers on 5,284 cases, 37 of which are in the tests;
  `docs/benchmarks.md` has its timings. Nothing uses it yet.
- `PlusRFB`: the whole picture comes first. A Mac answers only the latest
  update request it holds, and the incremental request the client sent
  behind its first request for everything took that request's place: on a
  Mac with macOS 27.3, in 5 of 6 logins no rectangle of the whole picture
  came in 20 seconds, only the places that changed. With a draft of this
  change the client got the whole picture in 8 of 8 logins on the same Mac,
  2.2 to 3.0 seconds after it was connected. The client now sends the
  request for everything alone, and after one it sends nothing but such a
  request until the area of the pixel rectangles that arrive (CopyRect
  included, pointer shapes not) reaches the area asked for; the request held
  back goes out at the header of the rectangle that completes it. An update
  that could answer the request and ends without the picture, such as the
  pointer's shape alone, brings the request for everything again, at most 3
  times for one picture, and what was counted stays counted. After a change
  of size the count starts again, and the request for everything leaves when
  the update that holds the change ends. In ordinary running one incremental
  request goes out at every update header, as before, and one is outstanding
  where there were two, until a change of size can make it two again
  (`docs/protocol/rfb.md` 3.11, 5.3, 8.2, 13.3 and 19, row 32; what the Mac
  showed is in 18.8). Against the test container, which
  merges requests, the first whole picture came as fast as before.
- `PlusRFB` live tests: one more, which connects to the test container 120
  times and times the first whole picture, from the first surface to the end
  call by which every pixel has come, also for the connections whose first
  update holds the pointer's shape and no pixel. `ScriptedStream`, the
  tests' scripted host, can answer the client's update requests as they
  come, as a host that merges them or as one that keeps only the latest.
- `scripts/check-package.sh` requires `docs/protocol/ard.md`, the notes on
  Apple Screen Sharing that PlusARD is to be written from, as it requires
  `rfb.md`. `CLAUDE.md` says that the one write-up it names has been read
  for those notes and is closed again, lists the published standards that
  may be read, and has a table of the PlusRFB files that are to follow
  sections of `ard.md`. No code changes.
- `scripts/check-package.sh` checks the imports of the scripts in
  `scripts/` as well as those of the sources and tests. `CryptoKit`, which
  `scripts/rfbcap.swift` imports for its digests, joins the allowed list.
- `PlusRFBBackend`: after `disconnect()` the owner no longer hears
  `.connecting`, also when `connect()` was called in the same turn of the
  main actor. Documentation only: `PlusRFBBackend` says that whole updates
  received before a host ended the connection can still reach the frame sink
  after `.disconnected`, rule 5 of `RemoteFrameSink` allows a backend that,
  and `RemoteUpdateStats.duration` says that it does not count the time an
  update waited, received, behind the one before it.
- `PlusRFB`: a host that closes the connection while the owner is asked for
  a password ends the wait at once, also when it had sent bytes it had no
  reason to send yet. It is reported as closed while waiting for the
  password, and no longer as a refused password once the owner has answered.
  Bytes such a host sends meanwhile are kept unread, one piece's worth and no
  more (`docs/protocol/rfb.md` 3.12).
- `PlusRFB`: a host's text, a refusal's reason or the desktop's name, is
  shown with its format characters (a right-to-left override, a zero-width
  space, a byte-order mark) turned into spaces, as its control characters
  already were, so that the sentence a person reads cannot show other words,
  or another order, than the host sent (`docs/protocol/rfb.md` 2.2).
- `PlusRFB` fuzz tests: the target that runs the whole client also checks
  what the client writes in answer (its two opening messages, then update
  requests only, and no more of them than two and one for each update
  header) and is given many more changes of size, now and then several in a
  row. A new target, `framer-standard`, frames updates at the real limits of
  `docs/protocol/rfb.md` 19: sizes up to 16,384 and 40,000,000 pixels and
  places at their edges, in rectangles that carry next to no data.
- `PlusRFB`: a host that changes the size of the screen again and again
  costs the client one request and one surface. The request for everything
  that follows a change of size (`docs/protocol/rfb.md` 8.2) is now the next
  request that the limits of section 19, row 32 allow, and a further change
  asks for nothing more until it has left; changes of size with no pixel
  rectangle between them make one surface, of the last size, keeping only what
  every size of the run had; and the delegate hears the newest size, not
  every one. Before, 4,001 changes in one update of 48 KB cost 4,001
  requests, surfaces and calls on the main actor.
- `PlusRFB`: tests against a real server, and benchmarks of the decoders.
  `LiveServerTests` connect the whole client, over the system's TCP, to a VNC
  server on this machine's loopback address that `PLUSRFB_LIVE_SERVER`
  names, and to no other host; without it they are skipped. They know the
  picture of the test container of `docs/protocol/rfb.md`: at each pixel
  format, with Raw, Hextile and ZRLE alone and with the balanced list, the
  client has to stay connected, receive pixels and show a frame marker that
  is never torn; Hextile and ZRLE have to give Raw's picture of a region
  that stands still; the handshakes of 3.3 and 3.7, a slow screen, a refused
  port and a disconnect in the handshake and between updates are played; and
  over twenty seconds they count how many of the server's frames reached the
  screen. `DecoderBenchmarks` decode whole frames of 1920 by 1080 and 5120 by
  2880 through the real decoders into a real surface, and compare each with
  a yardstick timed in the same process: copying the bytes, moving the rows,
  inflating the same zlib stream and writing the picture once. An ordinary
  run decodes every case once at 64 by 64 and checks the picture; with
  `PLUSRFB_BENCH=1` in an optimised build the ratios are held against
  limits. `docs/benchmarks.md` has the figures. Neither changes the client.
- Recorded connections to a real server, and the tool that makes them.
  `scripts/rfbcap.swift` is one file run as a script: a relay on the loopback
  address that writes down every byte both ways, a scripted client that holds
  no credential, and commands that check, show, scrub and describe a
  recording. It shares no code with `PlusRFB` and decodes no pixel. The first
  five recordings are of TigerVNC 1.13.1: the handshakes of 3.3 and 3.7, and
  the same 128 by 64 pixels as Raw, Hextile, ZRLE and Raw at 32, 16 and 8
  bits. The tests play each to the whole client, cut four ways, and every
  encoding has to give the Raw picture; the fuzz tests change them. Rule 8 of
  `CLAUDE.md` says what a recording and its note have to be, and
  `scripts/check-package.sh` checks it.
- `PlusRFB`: fuzz tests for everything that reads what a host sends: the
  handshake, the framer, each decoder at each pixel format, one ZRLE tile,
  Hextile's lengths, the bounded inflate, pointer shapes, clipboard text, and
  the whole client. In this process, from fixed seeds and with a fixed number
  of cases, so a run can be had again. Each case asks for eight things, from
  "no store outside the pixels" to "the same picture as the plain decoder of
  the tests"; `Tests/PlusRFBTests/FuzzTests.swift` lists them. A file names the
  case that is running, and a watchdog ends one that does not end itself.
  In the client they have found nothing wrong so far; in the notes, the bound
  of section 19, row 25, which was one item too low.
- `PlusRFB`: a ledger of the memory the client asks for itself, internal to
  the package and only there for tests. `RFBLimits.memory` counts every
  buffer whose size follows from something a host sent (a field of the
  handshake, the framebuffer, a pointer shape) and the decoders' own, and
  `RFBLimits.worstCase(for:)` says how much that can be at any one moment for
  a connection's largest framebuffer. Without a ledger, which is how every
  connection runs, nothing is counted.
- `PlusRFB`: the client. New public types: `PlusRFBBackend`, a
  `RemoteDesktopBackend` that speaks RFB, and `PlusRFBConfiguration` with
  `PlusRFBConfiguration.Quality`. Rule 5 of `CLAUDE.md` now says that a client
  adds the type that makes it and that type's configuration to what is public.
  It signs in with no login or with a VNC password, reads Raw, CopyRect,
  Hextile, ZRLE, pointer shapes, changes of size and LastRect at 32 and 16
  bits a pixel, sends keys, the pointer and the wheel, and carries Latin-1
  clipboard text both ways. Two actors do the work, each on a serial queue of
  its own: one reads, frames and writes and never waits, the other decodes
  into one IOSurface and makes every call to the frame sink. So the sink only
  ever sees whole updates, nothing is written while it is inside its end call,
  and what is received and not yet decoded is bounded at 8 MiB and one piece
  whatever the host sends: then reading stops and TCP holds the host back.
  `.disconnected` is the last event a delegate gets, and a connection that is
  over leaves nothing alive.
- `RemoteCore`: comments on `RemoteUpdateStats` only. `duration` says what a
  backend reports that decodes parts of an update on other threads, and
  `rectangleEncodings` that rectangles without pixels are not listed.
- `PlusRFB`: the parts the client's two lanes will share, all internal to the
  package. `Inbox` is the first-in first-out queue between the reader and the
  decoder: it wakes the decoder only when no drain is under way, lets go of an
  item's bytes the moment the item is taken, and never refuses one, because a
  full queue is for the reader to notice. `LatestSlot` holds one value for the
  main actor, the newest. `InputEncoder` turns keys, the pointer and the wheel
  into messages (`docs/protocol/rfb.md`, sections 5.4 and 5.5), with the
  positions clamped, the wheel released at the end of every step, and the
  modifier keysyms of section 15.5, row 11 for a host that greets as a Mac
  does. `CutText` converts clipboard text to and from Latin-1 (section 14.2).
  `UpdateMeter` splits the time of an update into decoding, waiting for bytes
  and the owner's callbacks.
- `PlusRFB`: ZRLE and the bounded inflate, internal to the package.
  `Inflater` is one zlib stream of a connection, decompressed with the
  system's zlib into room the caller offers and never a byte more, which is
  the guard against data built to expand without end. `ZRLEDecoder` reads
  every kind of tile of `docs/protocol/rfb.md`, section 7.6, also those no
  server has been seen to send, from the connection's one stream: the
  decompressed bytes land in a fixed buffer of twice the largest tile, whole
  tiles are drawn from it, and every one of a rectangle's bytes goes through
  the decompressor, the flush after the last tile included. What a rectangle
  decodes to, and the failure a bad one ends in, depend on its bytes alone
  and never on the pieces they arrived in; section 7.7 of the notes now says
  why that needs care with zlib and has the vector. `InflateBlock`, for
  rectangles whose decompressed size is known beforehand, lets exactly that
  many bytes out. zlib joins the allowed imports.
- `PlusRFB`: the framebuffer and the first decoders, all internal to the
  package. `RFBFramebuffer` is the remote screen as one IOSurface in exactly
  the layout `RemoteFrameSurface` asks for, with its size checked against
  `docs/protocol/rfb.md`, section 19, row 5, before anything is allocated.
  It starts as opaque black, and every pixel is stored with 255 in its
  fourth byte, because a reader that goes through Core Image takes that byte
  for alpha. `PixelCanvas` is the only code that stores into pixel memory: a
  decoder asks it for a row, a fill or a move inside its own rectangle, and
  the numbers are checked before memory is touched. Raw, CopyRect and
  Hextile decode straight into the surface from bytes that arrive in pieces
  of any size, at 32, 16 and 8 bits a pixel, and the Cursor rectangle
  becomes a premultiplied picture; each decoder counts what it consumed
  against what the framer passed on. The loops that touch pixels carry the
  compiler's own no-allocation annotation, so a loop that allocates does not
  build. Nothing drives the decoders yet outside the tests, which compare
  them, pixel for pixel, with a second decoder written from the notes alone.
- `PlusRFB`: what stands between the socket and the decoders, all internal
  to the package. The framer finds where each of the server's messages ends:
  it reads type bytes, headers, counts and lengths, checks every one against
  its row of `docs/protocol/rfb.md`, section 19, before it is used, and
  passes the bytes between them on as slices of the pieces they arrived in,
  with a plan for each rectangle so that no decoder reads a length again. It
  frames the four core messages and Raw, CopyRect, Hextile, ZRLE, Cursor,
  DesktopSize and LastRect; anything else ends the connection with a failure
  that names it. Received bytes are counted at the whole size of the piece
  they arrived in for as long as anything refers to them, which is what lets
  a reader bound memory. Hextile's lengths come from two functions the
  decoder will share. The flow controller decides when to ask for more: the
  next request at each update's header, at most two outstanding, none while
  two updates wait to be shown, at most 120 a second. Its half for
  continuous updates is written and tested and cannot be reached yet: no
  message that leads there is accepted.
- `PlusRFB`: the handshake, internal to the package, as a state machine with
  no socket and no clock: versions 3.3, 3.7 and 3.8 (a greeting above 3.8,
  such as a Mac's 3.889, is answered with 3.8), security types None and VNC
  authentication, ClientInit and ServerInit, with every length of
  `docs/protocol/rfb.md`, section 19, rows 1, 2 and 5 checked before a byte
  is kept. The VNC password response is DES through CommonCrypto with each
  key byte mirrored (section 3.7 of the notes has the vectors). A
  credential's bytes live in a buffer that is wiped after its one use and
  never shown. The login by account (type 30) is not built yet, and until it
  is nothing is taken from a host that offers it: such a host's VNC password
  challenge is never answered, so an account's password cannot leave as a
  response whose key can be searched for offline. CommonCrypto joins the
  allowed imports.
- `PlusRFB`: the byte stream the client will read and write, and its first
  carrier, both internal to the package. `RemoteByteStream` is the seam
  between the client and whatever carries its bytes: bytes arrive only when
  they are asked for, one piece for each request, which is how a client that
  is behind holds a host back. `NetworkByteStream` carries them over one TCP
  connection of the system's network stack, to the host and port it is
  given, with every keep-alive figure set so that a path that died is
  noticed in about 45 seconds. It is the only source file of the package
  that imports Network. Nothing connects yet: no code of the module makes a
  stream.
- `PlusRFB`: the first pieces of the client, written from
  `docs/protocol/rfb.md` and all internal: the client's limits (section 19 of
  those notes, one value a test can lower), its closed list of failures with
  the sentence each one shows, the protocol's numbers, a bounds-checked
  reader of the wire's basic types, the six core messages the client sends,
  and the three pixel formats with their CPIXEL and TPIXEL sizes and colour
  tables. The module still does nothing by itself and has no public API. The
  placeholder type that said so is gone.
- `RemoteCore`: `RemoteKeyboard.releaseStickyModifiers(at:)` lets go of the
  sticky modifiers alone, for an owner whose key bar or drawn keyboard has
  left the screen. A locked modifier comes up, an armed one goes off with
  nothing sent, and a modifier tap that still waits behind text is forgotten, so
  it can never arrive later as a lone tap. Text that is being typed, keys
  that are down and Caps Lock are not touched, and a modifier that a held
  key or a click is using goes off with it. `docs/keyboard.md` (section 10)
  has the row.
- `RemoteCore`: a drawn fn key. `RemoteKeyPress.functionKeyUsage` is the
  key number of an fn key an app draws, the package's own, above every USB
  key number. While a drawn key with it is down, `RemoteKeyboard`'s fn layer
  is on, as it is while `RemoteModifier.function` is armed or locked; nothing
  is sent for the key, it never repeats and it uses no armed modifier up. A
  hardware key that reports the number is not fn. `docs/keyboard.md`
  (section 6, item 7) and `docs/protocol/rfb.md` (section 1.8) say so.
- `RemoteCore`: four corrections to `RemoteKeyboard`. No public declaration
  changed. An accent made with Option on a hardware keyboard is composed
  once, by the host, which has the accent as an Alt chord: the letter after
  it is sent as itself, where the composed letter was sent as well, and a key
  that does not combine with an accent is typed, where it was lost. A held
  key stops repeating when Control, Alt or Super goes down or comes up: it
  went on as another combination, such as a plain "z" after Command-Z. A
  shortcut on a layout without Latin letters sends the Latin letter of the
  key's position. A letter in a shortcut never carries an accent the system
  put on it, while a digit on a key that is a letter without Shift (French)
  stays a digit, in a shortcut and after an accent. `docs/keyboard.md` has the
  rules and what is open, and now says what the pace of
  typed text bounds: characters in one call, not key events.
- `RemoteCore`: `RemoteKeyboard`, the keyboard layer, with
  `RemoteKeyboard.Configuration`. It turns text, key bar taps, sticky
  modifiers, shortcuts and physical keys (a hardware keyboard, or keys an app
  draws) into key events with real timing: a character is sent the way a US
  keyboard sends it, with Shift made to agree with it; Caps Lock is applied
  and never sent; a held key repeats as an up and a down (a setting); text of
  several characters is typed literally and at a pace; armed and locked
  modifiers, a click under an armed modifier, and releasing everything. A
  value with no clock: every call takes the time, and `nextDeadline` says
  when to call `advance(to:)`. `docs/keyboard.md` gives its rules. Rule 5 of
  `CLAUDE.md` now names the keyboard layer among what is public.
- `RemoteCore`: the keysym table and the values of a keyboard.
  `RemoteKeysym` gains `insert`, `forwardDelete`, `home`, `end`, `pageUp`,
  `pageDown`, `leftArrow`, `upArrow`, `rightArrow`, `downArrow`, and the
  left and right Shift, Control, Alt and Super keys (`shiftLeft` to
  `superRight`). New value types: `RemoteKeyEvent`, `RemoteModifier`,
  `RemoteModifierState`, `RemoteModifierFlags`, `RemoteNamedKey`,
  `RemoteKey`, `RemoteKeyPress` (with `RemoteKeyPress.Source` and
  `RemoteKeyPress.ID`) and `RemoteShortcut`. Not public: the rule from a
  character to its keysym and to the Shift a US keyboard holds for it, and
  the map from USB key numbers. `docs/protocol/rfb.md` now records the value
  and the source of every key and character, with our own capture for the
  values the RFC does not have.
- `RemoteCore`: `RemoteCredential` is `CustomReflectable`, and its mirror has
  no children. `dump` now writes one line for a credential, the one it takes
  from `debugDescription`, and no longer lists under it what the credential
  holds. A `Mirror` of a credential has no children.
- `RemoteCore`: the first version of the backend interface.
  `RemoteDesktopBackend` and `RemoteDesktopBackendDelegate`; connection state
  and errors (`RemoteConnectionState`, `RemoteBackendError`); credentials
  (`RemoteCredentialRequest`, `RemoteCredential`); capabilities
  (`RemoteBackendCapabilities`); input (`RemoteKeysym`,
  `RemotePointerButtons`); frames (`RemoteFrameSurface`, `RemoteFrameSink`,
  `RemotePixelSize`); statistics (`RemoteUpdateStats`, `RemoteStatsSink`).
- `PlusRFB` and `PlusARD`: placeholder targets with no public API.
