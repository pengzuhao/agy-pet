// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgyPetApp",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "AgyPetApp", targets: ["AgyPetApp"])
    ],
    targets: [
        .executableTarget(
            name: "AgyPetApp",
            path: "Sources/AgyPetApp",
            resources: [
                .copy("Resources/web")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Speech"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("Network"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMediaIO"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .testTarget(
            name: "AgyPetAppTests",
            dependencies: ["AgyPetApp"],
            path: "Tests/AgyPetAppTests"
        )
    ]
)
