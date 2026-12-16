// swift-tools-version:5.9
import PackageDescription

// Appka se skládá do .app v build.sh; SwiftPM jen kompiluje binárky.
// Release zůstává bez optimalizací a bez debug info jako dřívější swiftc build.
let unoptimized: [SwiftSetting] = [.unsafeFlags(["-Onone", "-gnone"], .when(configuration: .release))]
// Testovací host linkuje tytéž objekty knihovny jako appka; -enable-testing jen zviditelní interní symboly.
let testable: [SwiftSetting] = [.unsafeFlags(["-Onone", "-gnone", "-enable-testing"], .when(configuration: .release))]

// App Intents: překladač vypíše konstanty akcí (.swiftconstvalues), build.sh z nich udělá Metadata.appintents.
let intents: [SwiftSetting] =
  unoptimized + [
    .unsafeFlags([
      "-emit-const-values", "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend",
      "\(Context.packageDirectory)/scripts/appintents-protocols.json",
    ])
  ]

// Sparkle.framework leží v Contents/Frameworks, kam ho kopíruje build.sh.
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
    // Aktualizace appky; minor verze se zvedá ručně po kontrole změn.
    .package(url: "https://github.com/sparkle-project/Sparkle", .upToNextMinor(from: "2.10.1")),
    // Sdílený protokol s iPhone appkou; minor verze se zvedá ručně podle CHANGELOG balíku.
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
    // Testy mimo produkční binárku; do .app se nebalí.
    .executableTarget(
      name: "ScreenshotNoteTestHost",
      dependencies: [
        "ScreenshotNoteKit", "BridgeWire", .product(name: "ScreenshotNoteLink", package: "screenshot-note-ios"),
      ], swiftSettings: unoptimized, linkerSettings: frameworks),
  ],
  swiftLanguageVersions: [.v5]
)
