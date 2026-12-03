// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DriveAutoSweepApp",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "DriveAutoSweepCore",
            targets: ["DriveAutoSweepCore"]
        ),
        .executable(
            name: "DriveAutoSweep",
            targets: ["DriveAutoSweep"]
        ),
        .executable(
            name: "DriveAutoSweepSelfTest",
            targets: ["DriveAutoSweepSelfTest"]
        ),
    ],
    targets: [
        .target(
            name: "DriveAutoSweepCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("CoreServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "DriveAutoSweep",
            dependencies: ["DriveAutoSweepCore"]
        ),
        .executableTarget(
            name: "DriveAutoSweepSelfTest",
            dependencies: ["DriveAutoSweepCore"]
        ),
    ]
)
