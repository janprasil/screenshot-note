// swift-tools-version:5.9
import PackageDescription

// build.sh assembles the .app; SwiftPM only compiles the binaries.
// Release stays without optimizations and without debug info, like the earlier swiftc build.
let unoptimized: [SwiftSetting] = [.unsafeFlags(["-Onone", "-gnone"], .when(configuration: .release))]
// The test host links the same library objects as the app; -enable-testing only makes internal symbols visible.
let testable: [SwiftSetting] = [.unsafeFlags(["-Onone", "-gnone", "-enable-testing"], .when(configuration: .release))]

// App Intents: the compiler emits the action constants (.swiftconstvalues), build.sh turns them into Metadata.appintents.
let intents: [SwiftSetting] =
  unoptimized + [
    .unsafeFlags([
      "-emit-const-values", "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend",
      "\(Context.packageDirectory)/scripts/appintents-protocols.json",
    ])
  ]

// Sparkle.framework lives in Contents/Frameworks, where build.sh copies it.
let frameworks: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]

let package = Package(
  name: "ScreenshotNote",
  platforms: [.macOS(.v13)],
  products: [
    .executable(name: "ScreenshotNote", targets: ["ScreenshotNote"]),
    .executable(name: "screenshot-note-bridge", targets: ["ScreenshotNoteBridge"]),
    .executable(name: "ScreenshotNoteTestHost", targets: ["ScreenshotNoteTestHost"]),
  ],
  dependencies: [
    // App updates; the minor version is bumped by hand after reviewing the changes.
    .package(url: "https://github.com/sparkle-project/Sparkle", .upToNextMinor(from: "2.10.1")),
    // Protocol shared with the iPhone app; the minor version is bumped by hand per the package CHANGELOG.
    .package(url: "https://github.com/janprasil/screenshot-note-ios", .upToNextMinor(from: "0.4.0")),
  ],
  targets: [
    .target(name: "BridgeWire", swiftSettings: unoptimized),
    .executableTarget(name: "ScreenshotNoteBridge", dependencies: ["BridgeWire"], swiftSettings: unoptimized),
    .target(
      name: "ScreenshotNoteKit",
      dependencies: [
        "BridgeWire", .product(name: "Sparkle", package: "Sparkle"),
        .product(name: "ScreenshotNoteLink", package: "screenshot-note-ios"),
      ], swiftSettings: testable),
    .executableTarget(
      name: "ScreenshotNote", dependencies: ["ScreenshotNoteKit"], swiftSettings: intents, linkerSettings: frameworks),
    // Tests outside the production binary; not packaged into the .app.
    .executableTarget(
      name: "ScreenshotNoteTestHost",
      dependencies: [
        "ScreenshotNoteKit", "BridgeWire", .product(name: "ScreenshotNoteLink", package: "screenshot-note-ios"),
      ], swiftSettings: unoptimized, linkerSettings: frameworks),
  ],
  swiftLanguageVersions: [.v5]
)
