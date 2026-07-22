// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SSEyeEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SSEyeCore", targets: ["SSEyeCore"]),
        .library(name: "SSEyeSidecar", targets: ["SSEyeSidecar"]),
        .library(name: "SSEyeCapturePipeline", targets: ["SSEyeCapturePipeline"]),
    ],
    targets: [
        .target(name: "SSEyeCore"),
        .target(name: "SSEyeSidecar", dependencies: ["SSEyeCore"]),
        .target(name: "SSEyeCapturePipeline", dependencies: ["SSEyeCore", "SSEyeSidecar"]),
        .testTarget(name: "SSEyeCoreTests", dependencies: ["SSEyeCore"]),
        .testTarget(name: "SSEyeSidecarTests", dependencies: ["SSEyeSidecar"]),
        .testTarget(name: "SSEyeCapturePipelineTests", dependencies: ["SSEyeCapturePipeline"]),
    ]
)
