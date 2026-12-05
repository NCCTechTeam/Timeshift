// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Timeshift",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "TimeshiftRecorder", targets: ["TimeshiftRecorder"]),
        .executable(name: "TimeshiftPlayer", targets: ["TimeshiftPlayer"]),
    ],
    targets: [
        // Objective-C++ wrapper around the Blackmagic DeckLink SDK (headers copied into sdk/).
        .target(
            name: "DeckLinkBridge",
            path: "Sources/DeckLinkBridge",
            cSettings: [
                .headerSearchPath("sdk"),
                .unsafeFlags(["-fobjc-arc"]),
            ],
            cxxSettings: [
                .headerSearchPath("sdk"),
                .unsafeFlags(["-fobjc-arc"]),
            ],
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Foundation"),
            ]
        ),
        .target(
            name: "TimeshiftCore",
            path: "Sources/TimeshiftCore"
        ),
        .executableTarget(
            name: "TimeshiftRecorder",
            dependencies: ["DeckLinkBridge", "TimeshiftCore"],
            path: "Sources/TimeshiftRecorder"
        ),
        .executableTarget(
            name: "TimeshiftPlayer",
            dependencies: ["DeckLinkBridge", "TimeshiftCore"],
            path: "Sources/TimeshiftPlayer"
        ),
    ],
    cxxLanguageStandard: .cxx17
)
