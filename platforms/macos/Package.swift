// swift-tools-version: 5.9
import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let libsDir = "\(packageDir)/Libs"

let package = Package(
    name: "LidPopMac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "LidPopApp", targets: ["LidPopApp"])
    ],
    targets: [
        .target(
            name: "LidPopFFIHeaders",
            path: "Sources/LidPopFFIHeaders",
            publicHeadersPath: "."
        ),
        .target(
            name: "LidPopFFI",
            dependencies: ["LidPopFFIHeaders"],
            path: "Sources/LidPopFFI",
            linkerSettings: [
                .unsafeFlags(["-L", libsDir, "-llidpop_ffi"]),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("Foundation"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
            ]
        ),
        .target(
            name: "HalBridge",
            dependencies: ["LidPopFFI"],
            path: "Sources/HalBridge"
        ),
        .executableTarget(
            name: "LidPopApp",
            dependencies: ["LidPopFFI", "HalBridge"],
            path: "Sources/LidPopApp"
        ),
    ]
)
