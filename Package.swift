// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ringmic",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "RingCore"),
        .executableTarget(
            name: "ringmic",
            dependencies: ["RingCore"],
            exclude: ["Info.plist"],
            linkerSettings: [
                // CLI tools need an embedded Info.plist for Bluetooth / microphone TCC prompts.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                              "-Xlinker", "Sources/ringmic/Info.plist"]),
            ]
        ),
        .testTarget(name: "RingCoreTests", dependencies: ["RingCore"], resources: [.copy("Fixtures")]),
    ]
)
