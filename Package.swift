// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CallRecorder",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "CallRecorder", targets: ["CallRecorder"])],
    targets: [
        .target(name: "RealtimeAudio", publicHeadersPath: "include"),
        .executableTarget(name: "CallRecorder", dependencies: ["RealtimeAudio"]),
        .testTarget(name: "CallRecorderTests", dependencies: ["CallRecorder"])
    ]
)
