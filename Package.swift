// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Ask",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Ask",
            path: "Sources/Ask",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("WebKit"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .testTarget(name: "AskTests", dependencies: ["Ask"], path: "Tests/AskTests", exclude: ["Fixtures"]),
    ]
)
