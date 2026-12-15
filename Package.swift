// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WebMPlayer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "WebMPlayer", targets: ["WebMPlayer"]),
        .executable(name: "WebMPlayerCoreChecks", targets: ["WebMPlayerCoreChecks"]),
        .executable(name: "WebMPlayerMpvChecks", targets: ["WebMPlayerMpvChecks"]),
        .library(name: "WebMPlayerCore", targets: ["WebMPlayerCore"])
    ],
    targets: [
        .target(
            name: "WebMPlayerMpvShim",
            path: "Sources/WebMPlayerMpvShim",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I/opt/homebrew/include"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib", "-lmpv"]),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("OpenGL")
            ]
        ),
        .target(
            name: "WebMPlayerCore",
            path: "Sources/WebMPlayerCore"
        ),
        .executableTarget(
            name: "WebMPlayer",
            dependencies: ["WebMPlayerCore", "WebMPlayerMpvShim"],
            path: "Sources/WebMPlayer",
            linkerSettings: [
                // Report item 40: the packaged app finds libmpv and its libraries in Contents/Frameworks.
                .unsafeFlags(["-L/opt/homebrew/lib", "-lmpv", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .linkedFramework("ImageIO"),
                .linkedFramework("OpenGL")
            ]
        ),
        .executableTarget(
            name: "WebMPlayerCoreChecks",
            dependencies: ["WebMPlayerCore"],
            path: "Sources/WebMPlayerCoreChecks"
        ),
        .executableTarget(
            name: "WebMPlayerMpvChecks",
            dependencies: ["WebMPlayerCore", "WebMPlayerMpvShim"],
            path: "Sources/WebMPlayerMpvChecks",
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib", "-lmpv"]),
                .linkedFramework("AppKit"),
                .linkedFramework("OpenGL")
            ]
        )
    ]
)
