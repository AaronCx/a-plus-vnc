// swift-tools-version: 6.2
//
// PlusRemote: a remote desktop client stack (RemoteCore, PlusRFB, PlusARD).
// Copyright (c) 2026 Aaron Character. MIT licence, see LICENSE.
//
// DEPENDENCY POLICY: `dependencies:` is empty and stays empty. Apple system
// frameworks and the Swift standard library only. See CLAUDE.md.
//
// Kept on purpose at what the oldest toolchain that builds it accepts
// (swift-tools-version 6.2, the macOS 26 and iOS 26 SDKs): do not raise the
// tools version or use a newer API without checking every CI toolchain.
// No unsafe flags and no dynamic products: either would stop an app from
// pinning this package by version, or from linking it statically.

import PackageDescription

let package = Package(
    name: "PlusRemote",
    platforms: [
        .macOS(.v26),
        .iOS(.v26),
    ],
    products: [
        // The backend interface every client is written against: connection
        // state, input events, keysyms, frame surfaces, statistics.
        .library(name: "RemoteCore", targets: ["RemoteCore"]),
        // Our own RFB (VNC) client, written from docs/protocol/rfb.md.
        .library(name: "PlusRFB", targets: ["PlusRFB"]),
        // Our own Apple Screen Sharing client, written from
        // docs/protocol/ard.md. Being written.
        .library(name: "PlusARD", targets: ["PlusARD"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "RemoteCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PlusRFB",
            dependencies: ["RemoteCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PlusARD",
            // Built on PlusRFB's link, framer and decoders, which it reaches
            // through `package` declarations (CLAUDE.md, "PlusRFB files that
            // follow ard.md").
            dependencies: ["RemoteCore", "PlusRFB"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RemoteCoreTests",
            dependencies: ["RemoteCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PlusRFBTests",
            // PlusARD for its live test of a Mac, which shares the login
            // file's reader and the loopback rule with PlusRFB's own.
            dependencies: ["PlusRFB", "PlusARD"],
            // Recorded connections to real servers, each with its note, and
            // copied as they are: rule 8 of CLAUDE.md.
            resources: [.copy("Captures")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PlusARDTests",
            dependencies: ["PlusARD", "PlusRFB"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
