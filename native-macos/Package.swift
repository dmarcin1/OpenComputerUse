// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenComputerUseDaemon",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "open-computer-use-daemon", targets: ["OpenComputerUseDaemon"])
    ],
    targets: [
        .executableTarget(
            name: "OpenComputerUseDaemon",
            path: "Sources/OpenComputerUseDaemon",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision")
            ]
        )
    ]
)
