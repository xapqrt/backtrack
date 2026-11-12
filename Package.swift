// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Backtrack",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Backtrack",
            path: "Sources/Backtrack",
            swiftSettings: [.unsafeFlags(["-Osize"])],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Carbon"),
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
