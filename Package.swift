// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Callgrep",
    platforms: [
        // ScreenCaptureKit microphone capture needs macOS 15 (Sequoia) or later.
        .macOS("15.0"),
    ],
    targets: [
        .executableTarget(
            name: "Callgrep",
            path: "Sources/Callgrep"
        ),
        // `swift test` runs the logic tests (no screen, mic or permissions needed).
        .testTarget(
            name: "CallgrepTests",
            dependencies: ["Callgrep"],
            path: "Tests/CallgrepTests"
        ),
    ]
)
