# a+VNC

[![CI](https://github.com/AaronCx/a-plus-vnc/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/AaronCx/a-plus-vnc/actions/workflows/ci.yml)

A remote desktop client stack in Swift for iOS and macOS, with no
dependencies beyond Apple's system frameworks. Clean-room and MIT licensed.
It was written for [a+Terminal](https://github.com/AaronCx/a-plus-terminal)
and is meant to be used in other projects too. The Swift package inside is
called `PlusRemote`.

| Product | What it is | State |
|---|---|---|
| `RemoteCore` | The interface every backend is written against: connection state, input events, keysyms, the keyboard layer, frame surfaces, sound, statistics. | In use by a+Terminal. |
| `PlusRFB` | Our own RFB (VNC) client. | A whole client, written from `docs/protocol/rfb.md`. In a+Terminal's test builds, behind a switch; not in an App Store build yet. It has: no login, the VNC password, and the account login of a Mac (security type 30, with our own small integer arithmetic); Raw, CopyRect, Hextile and ZRLE; pointer shapes; changes of size; the clipboard. Still to come: Tight with JPEG, continuous updates, and asking a host for a size. |
| `PlusARD` | Our own Apple Screen Sharing client. | Written from `docs/protocol/ard.md`, for Standard mode. In a+Terminal's test builds, behind a switch of its own; not in an App Store build. It has: the login of type 33, Apple's encrypted records, the basic session (a still picture refreshed by requests), Standard mode with moving pictures, the cursor, input, the Mac's clipboard and the choice of displays, the attempt policy with the way back to the basic session, and new tries when a Mac closes before its greeting. High Performance, the Mac's screen as video, is written, off by default, and has shown the video of one real Mac for minutes: see [High Performance](#high-performance). Its sound is decoded into a buffer that the app hands in, and a tone played on a Mac came out as it went in. Still to come: what `docs/protocol/ard.md` 35 still asks of real Macs. |

## Using it

Add the package at an exact version. The interfaces can still change between
versions before 1.0.

```swift
.package(url: "https://github.com/AaronCx/a-plus-vnc.git", exact: "0.3.2")
```

```swift
.product(name: "PlusRFB", package: "a-plus-vnc")
```

`RemoteCore` alone is enough for code that draws a picture or sends input;
add `PlusRFB` where the connection is made. [API](#api) lists every public
type. Read [Security](SECURITY.md) first: ordinary VNC is not encrypted.

The package stands alone. It builds and tests with nothing else checked out,
and it depends on no app that uses it: it imports no app module, names no
path outside its own folder and reads no app build setting.

## Building and testing

```sh
swift build
swift test
```

Both need Xcode's toolchain (not the command line tools alone). The package
also builds and tests for the iOS simulator:

```sh
xcodebuild -scheme PlusRemote-Package -destination 'platform=iOS Simulator,name=<an installed iPhone>' test
```

`make check` runs the rules and the tests in both configurations, as CI does.
`scripts/check-package.sh` checks the package's own rules (no dependencies,
the allowed imports, this README's API list, no personal hosts, the recorded
connections and their notes). Run it before every commit.

Four kinds of test run only when asked. `LiveServerTests` connect to a VNC
server on this machine's loopback address that `PLUSRFB_LIVE_SERVER` names,
and are skipped without it. `LiveMacLoginTests` sign in to a Mac through a
forward to this machine's loopback address that `PLUSRFB_LIVE_MAC` names,
with the account in an owner-only file that `PLUSRFB_LIVE_MAC_LOGIN` names,
and are skipped without both; the same probe runs against a Mac played by
the tests in every run. `MediaLiveTests` try video against a real Mac
([Trying it against a real Mac](#trying-it-against-a-real-mac)).
`DecoderBenchmarks` and the timings in
`BigUIntTests` run when `PLUSRFB_BENCH=1` is set, in an optimised build;
`docs/benchmarks.md` has the last figures. `CLAUDE.md` gives the commands.

The tests of PlusARD's video decoder need a Mac whose hardware encodes and
decodes HEVC with 4:4:4 colour. GitHub's Macs have it. On a machine without
it they fail and say so. `PLUSARD_VIDEO_HARDWARE=none` declares such a
machine: they are then skipped with a warning, and a skip is not a pass.

`scripts/rfbcap.swift` records a connection to a VNC server for the tests,
and checks, scrubs and describes such recordings. Its first lines say how.

Requirements: Swift 6.2 or later, the macOS 26 or iOS 26 SDK or later.

## API

`RemoteCore` holds the interface that every client is written against, and
almost everything public is there. A client adds two types and no more: the
one that makes it, and that type's configuration. Every public type has a
documentation comment that states its contract. This is the list: every
public type, one list item each, with its members.

**The backend**

- `RemoteDesktopBackend` (protocol, main actor): one connection to one
  remote desktop. `connect()`, `disconnect()`, `key(_:down:)`,
  `pointer(x:y:buttons:)`, `scroll(x:y:dx:dy:)`, `sendClipboard(_:)`,
  `requestDisplay(size:)`, `chooseDisplay(_:)`, and the properties
  `delegate`, `capabilities`, `frameSink`, `statsSink` and `sound`: the
  buffer the host's sound goes to, nil at first, which is off, and to be set
  and cleared at any time. `sendClipboard(_:)`, `requestDisplay(size:)` and
  `chooseDisplay(_:)` have default implementations that return false, and
  `sound` has one that stays nil.
- `RemoteDesktopBackendDelegate` (protocol, main actor): the connection's
  events. `backend(_:didChangeState:)`, `backend(_:didRequest:completion:)`
  (a credential request, answered through `completion`),
  `backend(_:didChangeFramebufferSize:)`,
  `backend(_:didUpdateCursorShape:hotspot:)`, `backend(_:didMovePointerTo:)`,
  `backend(_:didReceiveClipboard:)`, `backend(_:didChangeMode:)` and
  `backend(_:didUpdateDisplays:current:)`; the last three have default
  implementations that ignore what they are given.
- `RemoteBackendCapabilities` (option set, its `rawValue` a `UInt32`): the
  optional things a backend can do. `init(rawValue:)`, and the options
  `clipboardSend`, `clipboardReceive`, `displaySizeRequest`,
  `updateStatistics`, `displayChoice` and `sound`. A backend without a
  capability returns false from the matching call and sends nothing; without
  `sound` nothing is written to its buffer. `PlusARD` has `sound` while High
  Performance is on the screen, `PlusRFB` never.
- `RemoteSessionMode`: what kind of session a backend runs, for a backend
  that can run more than one. `init(name:isEncrypted:notice:videoFailure:)`,
  the last nil by default, `name`, `isEncrypted`, `notice`, the one line about
  what was given up, or nil, and `videoFailure`: why there is no video
  although it was asked for, or nil. A `RemoteSessionMode.VideoFailure` is
  `needsDirectConnection`, `cannotDecode`, `unavailable`, `notOffered`,
  `portsClosed`, `protocolChanged`, `unreadable` or `stopped`; its `rawValue`
  is a `String`, and `allCases` lists them.
- `RemoteDisplay` (`Identifiable`): one display of the host.
  `init(id:isMain:pixelSize:)`, `id` (the host's own number, a `UInt32`),
  `isMain` and `pixelSize`.

**State, errors and credentials**

- `RemoteConnectionState`: `connecting`, `connected`, `disconnecting`,
  `disconnected(RemoteBackendError?)`.
- `RemoteBackendError` (an `Error`):
  `init(_:message:offersUnencryptedRetry:)`, the last false by default, a
  `category` (a `RemoteBackendError.Category`: `authentication` or
  `connection`), a `message` a person can read, which is also its
  `errorDescription`, and `offersUnencryptedRetry`: the host could still be
  reached without encryption, a step an owner may offer the person and the
  backend never takes by itself.
- `RemoteCredentialRequest`: what the host wants. `init(form:)`; its `form`
  (a `RemoteCredentialRequest.Form`) is `password` or `usernameAndPassword`.
  Never answer `password` with the password of an account: the answer can be
  recorded and searched for offline. Answer with nil instead.
- `RemoteCredential`: `password(_:)` or `usernamePassword(username:password:)`.
  It never shows what it holds: `description` and `debugDescription` give
  the name of the case and nothing else, and `customMirror` has no children,
  so `dump` and `Mirror` show no more.

**Input**

- `RemoteKeysym`: an X11 keysym. `rawValue` (a `UInt32`), `init(rawValue:)`,
  `init(_:)`, and the constants `backspace`, `tab`, `return`, `escape`,
  `insert`, `forwardDelete`, `home`, `end`, `pageUp`, `pageDown`,
  `leftArrow`, `upArrow`, `rightArrow`, `downArrow`, `shiftLeft`,
  `shiftRight`, `controlLeft`, `controlRight`, `altLeft`, `altRight`,
  `superLeft` and `superRight`. `docs/protocol/rfb.md` has the value of each
  and where it comes from.
- `RemotePointerButtons` (option set, its `rawValue` a `UInt8`):
  `init(rawValue:)`, and the buttons `left`, `middle` and `right`.

**Keyboard values**

Plain values for what a person did on a keyboard and for what goes to the
host, so that no user-interface framework is needed to describe either.

- `RemoteKeyEvent`: one key going down or coming up on the host. `keysym`,
  `down` and `init(keysym:down:)`.
- `RemoteModifier`: the modifiers of a keyboard, by what the key is called
  on the client: `control`, `option`, `shift`, `command`, `windows` and
  `function`. Its `rawValue` is a `String`, and `allCases` lists them.
- `RemoteModifierState`: a modifier as a key bar shows it: `off`, `armed`
  (it applies to the next key or click) or `locked`.
- `RemoteModifierFlags` (option set, its `rawValue` a `UInt8`): the modifier
  state a hardware keyboard reports with a key press. `init(rawValue:)`, and
  the options `capsLock`, `shift`, `control`, `option`, `command` and
  `numericPad`.
- `RemoteNamedKey`: a key that has a name and no character. `escape`, `tab`,
  `return`, `backspace`, `forwardDelete`, `insert`, `home`, `end`, `pageUp`,
  `pageDown`, `leftArrow`, `upArrow`, `rightArrow`, `downArrow` and `f1` to
  `f12`. Its `rawValue` is a `String`, and `allCases` lists them.
- `RemoteKey`: the key of a key bar or of a shortcut: `character(_:)` or
  `named(_:)`.
- `RemoteKeyPress`: one physical key going down, named by its USB key number
  (a position on the keyboard, not a character).
  `init(source:usage:characters:charactersIgnoringModifiers:modifiers:)`,
  `id`, `characters`, `charactersIgnoringModifiers` and `modifiers`. Its
  `RemoteKeyPress.Source` is `hardware` (the two strings and the flags are
  what the system reported) or `drawn` (a key an app drew, which has a
  position only). Its `RemoteKeyPress.ID` names the key for its release:
  `source`, `usage` and `init(source:usage:)`. `functionKeyUsage` is the
  key number of an fn key an app draws, the package's own and above every
  USB key number: while such a drawn key is down the fn layer is on, and
  nothing is sent for the key itself.
- `RemoteShortcut`: a key combination sent as one action. `init(_:_:)`,
  `modifiers` and `key`, which is nil for the modifiers alone.

**The keyboard layer**

- `RemoteKeyboard`: turns what a person does on a keyboard into key events
  for the host, with real timing. A value with no clock and no timer: every
  call takes the time and returns the `RemoteKeyEvent`s to send, in order.
  `init(configuration:)` and `configuration`. The sources:
  `insertText(_:at:)`, `tap(_:at:)`, `keyDown(_:at:)`, `keyUp(_:at:)`,
  `tapModifier(_:at:)` and `perform(_:at:)`. Around a click:
  `pointerButtonsWillGoDown(at:)` and `pointerButtonsDidGoUp(at:)`. Time:
  `nextDeadline` (when to call `advance(to:)` next, or nil) and
  `advance(to:)`. Letting go: `releaseKeys(from:at:)`,
  `releaseStickyModifiers(at:)`, `releaseAll(at:)`, `reset()` and
  `setConfiguration(_:at:)`. What a key bar shows:
  `state(of:)`, `isCapsLockOn` and `pendingTextCount`. Its
  `RemoteKeyboard.Configuration` holds `commandSendsControl`,
  `repeatsHeldKeys`, `repeatDelay`, `repeatInterval`, `doubleTapWindow`,
  `textBurst`, `textSlice`, `textInterval` and `maximumTextLength`, and has
  `init()` for the defaults. `docs/keyboard.md` gives its rules and the
  reasons for them.

**Frames**

- `RemoteFrameSurface` (protocol): the pixels of the remote screen, 32-bit
  BGRA, rows top-down. `pixelWidth`, `pixelHeight`, `ioSurface` and
  `withReadAccess(_:)`.
- `RemoteFrameSink` (protocol): takes a backend's frames and puts them on
  screen. `attach(source:)`, `framebufferDidChange(_:source:)`,
  `framebufferDidUpdate(_:x:y:width:height:source:)`,
  `framebufferUpdateDidEnd(source:)` and `detach(source:)`. The frame calls
  come from the backend's decoding thread; a frame on screen is always one
  whole update. For a host that sends its screen as video: `canShowVideo`,
  the sink's word that it can show that, `videoPictureDidArrive(_:source:)`
  and `videoDidEnd(source:)`. These three have default implementations: the
  word is false, and the calls, which are then never made, do nothing. A
  backend that connects again by itself attaches the new source without a
  `detach` of the old one; the last picture stays until the new source
  brings one.
- `RemoteVideoPicture`: one whole picture of a video stream, still in the
  decoder's own buffers and colours. `pixelWidth`, `pixelHeight`, `strips`
  (up to `maximumStripCount`, four, from the top down), `matrix`,
  `isFullRange`, `timeStamp` (the host's own), `arrivalTime` (on the
  system's uptime clock) and `hostTime`, nil when a backend does not know it.
  Its
  `init(pixelWidth:pixelHeight:strips:matrix:timeStamp:arrivalTime:hostTime:)`
  gives nil for strips that do not cover the picture. Where the host left out a
  part, or a part was lost, the strip is that of the picture before, in the same
  buffer. A
  `RemoteVideoPicture.HostTime` says when the host took the picture, by the
  host's clock: `seconds`, which do not wrap and never fall, and `stream`,
  the count they belong to, both set through `init(stream:seconds:)`. Only the
  difference between two pictures of one `stream` means anything: another
  number says that the count began anew, and no number comes twice while the
  app runs. It is the host's word, so a sink bears a jump. A
  `RemoteVideoPicture.Strip` has `pixels` (a `CVPixelBuffer`), `firstRow`
  and `rowCount`, set through `init(pixels:firstRow:rowCount:)`;
  `RemoteVideoPicture.Matrix` is `itu601`, `itu709` or `itu2020`. `PlusARD`
  makes such pictures.
- `RemotePixelSize`: a size in whole pixels. `init(width:height:)`, `width`
  and `height`.

**Sound**

- `RemoteSoundBuffer` (class): the host's sound on its way from a backend to
  the thread that plays it, as `Float`: `sampleRate` is 48,000 and
  `channelCount` two. The app makes one with `init()`, sets it as the
  backend's `sound` and reads from it on its audio thread:
  `read(left:right:frames:)` always fills both blocks, with silence where
  nothing is there, and returns false when that is all. It takes no lock and
  allocates nothing, so it may be called in a real-time callback. The
  backend is the writer: `write(_:)` takes left and right in turn; `clear()`
  lets everything go that waits; `target` is how many frames gather before the
  first is heard, at the start and each time the buffer ran dry (40 ms at
  first, from 10 to 150 ms).
  `waiting` is how many frames wait, and `dryCount` how often it ran dry. A
  reader that was away and comes back to more than 200 ms goes on with the
  newest `target` frames of those that wait. When nobody reads for about 680
  ms there is no more room: what is written then is dropped and what waits is
  cleared, so nothing from a long absence is heard behind it. Every place
  where the sound stops, starts or jumps is a fade of 2 ms. One writer and one
  reader at a time. The package opens no audio device and no audio session:
  playing is the app's.

**Statistics**

- `RemoteUpdateStats`: what a backend measured for one update.
  `rectangleEncodings`, `duration`, `readWait`, `callbackTime`, `byteCount`
  and `framebufferSize`, all set through
  `init(rectangleEncodings:duration:readWait:callbackTime:byteCount:framebufferSize:)`.
- `RemoteVideoStats`: what a backend says once a second of a video that runs.
  `packetsLost`, of the picture and the sound together, less those that came
  late after all;
  `keyPicturesRequested`, how many key pictures were asked for by reason
  (without a reason that never occurred), and `keyPicturesReceived`, how many
  came, asked for or not; `picturesCut`, how many pictures the host left a part
  out of, whose old rows stay until it sends new ones; `picturesPatched`, how many
  were shown with old rows because something was lost; `jitterMilliseconds`, as
  RFC 3550 counts it, of the picture; and `longestSilenceMilliseconds`, the
  longest time in which nothing came at all, of those that ended in the last
  second and the one that goes on; and `isRateLowered`, whether the picture's
  limit was lowered because the network lost too much, which it stays for the
  rest of the connection.
  The counts are for one connection's video: a new connection begins at zero.
  All set through
  `init(packetsLost:keyPicturesRequested:keyPicturesReceived:picturesCut:picturesPatched:jitterMilliseconds:longestSilenceMilliseconds:isRateLowered:)`,
  where `picturesCut` and `picturesPatched` are 0 and `isRateLowered` false by
  default.
  `RemoteVideoStats.KeyPictureReason` is `packetsMissing`, `pictureUnfinished`
  (the rest did not come in time), `streamEndMissing` (the host says that it
  sent more), `partLeftOut` (the host has left the same part out for
  too long; a picture that it cuts now and then needs no key picture),
  `decoderFellBehind`, `decoderRefused`, `unreadable` or `noBeginning`; others
  may follow. For a request that is repeated the first reason counts.
- `RemoteStatsSink` (protocol): receives the figures of each update as
  `backendDidFinishUpdate(_:)`, those of a video as
  `backendDidMeasureVideo(_:)` and the backend's diagnostics as
  `backendDidNote(_:)`. The last two have a default implementation that ignores
  them. All of it comes on threads of the backend's own.
- `RemoteDiagnostic`: a fact about the protocol for a developer's overlay,
  numbers and names and never content. `init(code:detail:)`, `code` and
  `detail`.

RemoteCore collects nothing and sends nothing anywhere: statistics go to the
sink the app supplies and no further.

**The RFB (VNC) client**

In the module `PlusRFB`:

- `PlusRFBBackend` (class, main actor): a `RemoteDesktopBackend` that speaks
  RFB. One object is one connection. `init(configuration:)`, and the
  interface's own members and no others: `connect()`, `disconnect()`,
  `key(_:down:)`, `pointer(x:y:buttons:)`, `scroll(x:y:dx:dy:)`,
  `sendClipboard(_:)` (false for a text of more than 1 MiB),
  `requestDisplay(size:)` (always false: this client does not ask a host for a
  size yet), `delegate`, `capabilities` (`updateStatistics` from the start,
  `clipboardSend` and `clipboardReceive` as well while the connection is up),
  `frameSink` and `statsSink`. It never calls `backend(_:didMovePointerTo:)`:
  section 8.5 of `docs/protocol/rfb.md` says why. A connection to a Mac begins
  1.2 seconds after the last session with it at the earliest, because a Mac can
  hang up on an earlier one. A host that closes or resets the connection before
  it answers, with nothing sent but its greeting at most, is tried again after
  1, 2, 4 and 6 seconds, but not later than 20 seconds after the first try;
  `backend(_:didChangeMode:)` says so with a notice, and comes again without it
  before `.connected`. That is the only mode it reports.
- `PlusRFBConfiguration`: where the connection goes and what the host is asked
  for. `init(host:port:quality:)`, with port 5900 and the balanced quality as
  defaults, and `host`, `port` and `quality`. Its
  `PlusRFBConfiguration.Quality` is `sharp`, `balanced` or `fast`; its
  `rawValue` is a `String`, and `allCases` lists them. The credential is not
  part of it: the delegate is asked for one when the host wants it, a
  password alone (`password`) for the VNC password, a name and a password
  (`usernameAndPassword`) for the account login of a Mac. A host that offers
  the account login is never answered with the VNC password.

**The Apple Screen Sharing client**

In the module `PlusARD`:

- `PlusARDBackend` (class, main actor): a `RemoteDesktopBackend` that speaks
  Apple's Screen Sharing to a Mac, written from `docs/protocol/ard.md`. One
  object is one connection. `init(configuration:)`, the interface's members
  `connect()`, `disconnect()`, `key(_:down:)`, `pointer(x:y:buttons:)`,
  `scroll(x:y:dx:dy:)`, `chooseDisplay(_:)` (one display by the Mac's
  number, or all with nil; a Mac that does not switch within 3 seconds is
  told with a mode notice), `delegate`, `capabilities` (`updateStatistics`;
  `clipboardReceive` only with `clipboard: .fromMac`; `displayChoice` once
  the Mac has sent its display layout; `sound` while High Performance is on
  the screen, and right already when `backend(_:didChangeMode:)` tells of it;
  never `clipboardSend`), `frameSink`, `statsSink` and `sound`, which counts
  at once and is kept for every connection the object makes; not
  `sendClipboard(_:)` or `requestDisplay(size:)`, whose defaults return
  false. Two members beyond the interface: `hostRecord`, the configuration's
  record as it now stands, updated the moment the Mac's proof is right, and
  `onHostRecordChange`, called on the main actor with each new record before
  any event that ends the attempt it came from; set it before `connect()`
  and keep the record with the host. It signs in with login type 33 and asks
  the delegate for `usernameAndPassword`: answer at once, or with nil. One
  `connect()` makes at most three logins, each announced first with
  `backend(_:didChangeMode:)` and with no `.disconnected` between them. With
  `highPerformance` there can be more, and not each is announced: see
  [High Performance](#high-performance). An end whose
  `RemoteBackendError.offersUnencryptedRetry` is true may be offered to the
  person as a connection with `mode: .vnc`. A Mac that closes before it
  answers, as one did for some seconds after a session, is tried again as by
  `PlusRFBBackend`, which counts as no login. Its session is
  Standard mode: the Mac sends pictures by itself where the screen changes,
  at half the pixels of a Retina display unless the quality is `sharp`, and
  the main display alone when there are several; `mode: .standardBasic`
  pins the basic session, a still picture refreshed by requests. With
  `highPerformance` it goes over to video and back by itself; see
  [High Performance](#high-performance).
- `PlusARDConfiguration`: how to reach one Mac and what this app has learnt
  about it.
  `init(host:port:quality:clipboard:mode:hostRecord:unencryptedFallback:highPerformance:)`
  with port 5900, `balanced`, `off`, `automatic`, an empty record,
  `ifNeverProved` and false as defaults, and the same eight properties.
  `PlusARDConfiguration.Quality` is `sharp`, `balanced` or `fast`;
  `PlusARDConfiguration.Clipboard` is `off` or `fromMac`;
  `PlusARDConfiguration.Mode` is `automatic`, `standard`, `standardBasic` or
  `vnc` (plain VNC, not encrypted: the person's choice);
  `PlusARDConfiguration.UnencryptedFallback` is `ifNeverProved` or `never`;
  each has a `String` `rawValue` and `allCases`.
  `PlusARDConfiguration.HostRecord` (`Codable`) holds no secret:
  `hasProvedAccount` and `publicKeyDigest` (SHA-256 of the Mac's RSA key),
  with `init(hasProvedAccount:publicKeyDigest:)`.

## High Performance

Apple's name for a Mac's screen sent as video over UDP, instead of rectangles
over TCP. `PlusARDConfiguration.highPerformance` turns it on; it is off by
default. It is young, and has been tried with one Mac: read what is proved,
below, before you turn it on for anybody.

A session starts in Standard mode. After its first picture the client offers
video, and the first whole picture of it takes the screen's place
(`videoPictureDidArrive(_:source:)`, mode "High Performance"). When the Mac
refuses, or video does not start, stops or cannot be read, the session goes
back to Standard mode, with the last picture on the screen until the Mac draws
again, and `RemoteSessionMode.videoFailure` says why.

Time in which the app did not run is not taken for silence: behind it video goes
on in the same session, if the connection is still there. A Mac can have given
it up meanwhile, or the system can have taken the client's sockets away. Then
the client connects again by itself, as after any other end of video.

When nothing at all comes any more, the network is gone and not the video: the
session stays as it is, with the last picture, and goes on by itself when the
network is back. It ends its video when the main connection is given up, after
about 45 seconds, and after a minute at the latest. When only the video is
blocked, it gives way to Standard mode after 7 seconds at the latest, or after
10 when the sound still comes. While the network loses so much that no picture
gets whole, video goes on for 10 seconds at most, and for up to 10 more from the
moment the Mac takes the lower limit (below). A Mac has 10 seconds to answer the
first offer, during which the screen stands still.

A picture comes as four strips, and when a packet is lost, only what is made from
its strip stands still. The rest goes on, and the key picture that the client asks
for at once makes it whole again. In four runs with one Mac, with a limit of 8
Mbit/s and single packets thrown away on purpose, it was there after 31 to 92
milliseconds on average, by the run, and no part stood still for more than 0.26
seconds. `RemoteVideoStats.picturesPatched` counts the pictures with such old
rows. When so much is lost at once that it hits all four, the whole picture waits,
and so does everything at the beginning of a video, also of the one with the lower
limit, until a first picture is whole. Should a device's decoder not go on behind
a loss, the client finds that out the first time and waits for the key picture for
the rest of that connection, as versions up to 0.3.1 always did; the diagnostic
`media.loss` says so (`docs/protocol/ard.md` 26.3, item 14).

The one Mac that was measured did not aim at less by itself when the network lost
packets. So the client asks for less: when 100 packets or more were lost in each
of two seconds within 30, it makes one more offer in the running video, with a
limit of 8 Mbit/s. The picture is coarser then while it moves. If the Mac does
not take the offer, the client goes on with the video there is, for as long as
the Mac sends it. A Mac that takes it late is followed all the same, however late.
The limit is not raised again in that connection, nor in those that the same
backend makes after it, unless the Mac refused it. `RemoteVideoStats.isRateLowered`
and the diagnostic `media.rate` say so (`docs/protocol/ard.md` 26.4 and 29.5).

The Mac's sound comes with the video and goes with it: `capabilities` has
`sound` from the `backend(_:didChangeMode:)` that tells of High Performance to
the one that tells of its end. While the owner has a `RemoteSoundBuffer` in the
backend's `sound`, the client decodes into it what the Mac plays: stereo at
48,000 Hz, with 40 milliseconds waiting in the buffer, and more after it has run
dry. Lost packets are filled so that they do not click, and the difference of
the two computers' clocks is evened out. Without a buffer nothing is decoded.
When a hundred packets of it cannot be decoded, and no whole second of sound
between them could be, the sound is given up for that connection, with a mode
notice and without the capability, and the video goes on.
`docs/protocol/ard.md` 28.5 has the rules.

When the Mac's display goes to sleep the last picture stands for as long as it
sleeps. When it wakes, the Mac ends its video and says that it waits, and the
client offers it again in the same session.

Once video was offered, the way back is a new connection without it, which the
client makes by itself: the delegate is asked for the credential again and
hears `.connecting` and `.connected`, and the login counts as one of the three
of a `connect()`. It begins 1.2 seconds after the end of the old one, because a
Mac needs a moment between two. While the Mac cannot be reached it goes on
trying, for about 45 seconds after the end of video, in which the app has to
run, and so it does when the network breaks before the new connection has a
picture. A try that begins later than the first is not announced, and it counts
only if the one before it had got as far as the login. Video is not offered
again, with one exception: when it had run for a minute or more, without the
time of gaps and pauses, and then stopped, the new connection offers it once
more, and its login does not count. The login for a display that turns (below)
does not count either. `docs/protocol/ard.md` 29.4 and 29.5 have every step,
wait and reason.

What the client proposes to the Mac, for the sound and for the picture, it
makes itself (`docs/protocol/ard.md` 20.6): fixed numbers, and random
identifiers that are drawn anew for each connection. Apple's viewer also
names the model of its computer, the version of its system and its clock
there. This client leaves them out: its proposals say nothing about the device
or about who holds it. When the system's random generator fails there is no
proposal, and the session says `unavailable`.

What it needs and does not do:

- A frame sink whose `canShowVideo` is true.
- A direct connection to the Mac. Behind a forward to this machine's own
  loopback address it is not tried. A forward that ends on another machine
  looks direct, and there only the waits find out.
- UDP ports 5900 and 5901, open in both directions between the two.
- A device that decodes HEVC with 4:4:4 colour in hardware. The Mac can send
  4:2:0 too; the client does not ask for it.
- A network that carries the video. The client names 60 Mbit/s as the limit, of
  which a Mac was seen to use 15 to 37 on average, by the size and by what the
  screen shows, and up to 76 in single seconds. It lowers the limit to 8 by
  itself when too much is lost. There is no setting for it.
- Sound is received whether anybody listens or not, about 21 kbit/s of it when
  the Mac is silent: no clean way to tell the Mac to leave it out is known. The
  package plays nothing itself. The app reads the buffer, and the audio session
  is the app's.
- Sound and picture are not lined up with each other. The sound is later by what
  waits in the buffer.
- When the display turns from lying to upright, the client connects again.
- The host scale is not sent again for a display the Mac makes during the
  session.

**Proved with one real Mac,** with Apple silicon and macOS 27.3, with one
display, on 2026-12-22 and 23: PlusARD on another Mac, on the same Wi-Fi
network with a weak signal, with the proposals it makes itself
(`docs/protocol/ard.md` 33.16). Video of 2880 by 1800 pixels came 0.7 to 3.2
seconds after the offer, and once, in a bad moment, after 6.8, with 60 pictures
a second in good moments. In four minutes of a bad quarter of an hour it was
56.8 a second, with 0.5 percent of the packets lost and standstills of up to
2.3 seconds; with a quarter of them lost, for 42 seconds, it was still 35.7.
Behind gaps of 9 to 40 seconds without any network, one of which began 3
seconds after the first picture, and behind pauses of the client of 35, 75 and
120 seconds, the video went on by itself within 0.6 seconds. In another pause
of 120 seconds the Mac hung up, and the client connected again. When the Mac's
display had slept and woke, the video was back within 2 seconds, also with a
gap in the network during the sleep. 100 seconds without any input ended
nothing. The Mac's refusal, the new connection behind video, and the end of the
Mac's packets when the client leaves were seen too.

**Built from what was seen, and tried only with a Mac that the tests play:**
the new connection after a pause in which the Mac closed in order; a display
that wakes with another size; and what happens in a gap longer than 40 seconds.
So is what the client does when nothing at all comes for a moment and then
everything at once, as on a weak wireless network: pauses of up to a second at
random places brought no request for a key picture and cost no picture
(`docs/protocol/ard.md` 26.3 and 33.17). And so is what follows when a Mac refuses
the lower limit, passes it over or takes it late: no real one has been seen to do
any of the three.

**Seen with one Mac, on one day:** the lower limit, and what the client shows
behind a loss. On 2026-12-31 a Mac with macOS 27.3.1 took the offer for the lower
limit in the running video three times. Twice the client had asked by itself,
after losses that were made on purpose (`docs/protocol/ard.md` 33.19). In four runs
the picture went on behind single lost packets, and the decoder, another Mac's,
reported no error. With a limit of 8 Mbit/s from the first offer on, and one
packet of 500 thrown away on purpose, a trial version showed 48 to 49 pictures a
second, where waiting for the key picture gave 40 to 42, in two runs each. When
the network lost more than a thousand packets at once, at the usual limit, it made
no difference (`docs/protocol/ard.md` 33.20).

**The sound, seen once:** a quiet tone that we played on the Mac was decoded
whole, with the loudness it was made with.

**Not proved:** how the sound sits beside the picture, and whether the Mac goes
on playing it itself; a pause of the app on a phone; whether a phone's decoder
goes on behind a loss; a Mac whose display is dark before the session begins: if
it does not answer the offer, the session stays in Standard mode; another Mac or version of macOS, and what one says that cannot do
it; several displays; a network with a router in between; sessions longer than
some minutes, and the memory they take.

### Trying it against a real Mac

By the Mac's owner or with the owner's leave, from another computer on the
same network, with Screen Sharing or Remote Management turned on at the Mac. It
needs the Mac's address and a login, and no file of proposals.
`MediaLiveTests` signs in once, shows Standard mode, offers video, watches it
for 20 seconds and closes. It sends no key, no pointer event and no clipboard
text.

```sh
PLUSARD_LIVE_MEDIA_MAC=<the Mac's address>:5900 \
PLUSRFB_LIVE_MAC_LOGIN=<path of the login file> \
PLUSARD_LIVE_DISPLAY=2000x1408,1600x1152 PLUSARD_LIVE_SECONDS=60 \
swift test --filter MediaLiveTests/testARealMacShowsVideo
```

- The address is in numbers, `[...]` around one of IPv6, and never one of the
  loopback: a direct path is what is tried.
- The login file has two lines, the account's name and its password. It
  belongs to the user who runs the test, has mode 600 and is kept outside this
  folder. Anything else is refused before a connection is made.
- `PLUSARD_LIVE_PROPOSALS=<path>` is optional. It names a file with proposals
  to try in place of the client's own, kept like the login file, in JSON:
  `{"sound": "<base64>", "picture": "<base64>", "soundName": <number>, "pictureName": <number>}`.
  The two names are the identifiers inside the proposals; leave both out if
  they are not known. No such file may be put into this repository: proposals
  recorded from Apple's viewer name the computer that made them.
- `PLUSARD_LIVE_DISPLAY` is optional: sizes in pixels of displays to ask the
  Mac for. The first leads the session, the others follow at equal
  distances. `PLUSARD_LIVE_SECONDS` is optional too, from 5 to 3600.

Lines that begin `live-media:` say each step with its time, and every second
the counters: pictures shown, rectangles, packets, what was refused, late or
lost, key pictures asked for, what became of the sound's packets, with the
loudest sample of that second as a number, and what each socket took and
dropped. The sound is read in memory and played nowhere. They name no address,
no account, no key and no byte of a proposal. Without the first two variables
the test is skipped, and a skip is not a pass.

## Where the protocol knowledge comes from

`docs/protocol/` holds every protocol fact the code relies on, in our own
words, each with its source. `docs/keyboard.md` gives the rules of the
keyboard layer that rest on them. The rules about which sources may be read
are in `CLAUDE.md`. They are strict, and they apply to every contributor.

## Licence

MIT. Copyright (c) 2026 Aaron Character. See `LICENSE`.
