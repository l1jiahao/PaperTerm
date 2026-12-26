// swift-tools-version: 6.2
import PackageDescription

let packageDir = Context.packageDirectory
let mupdfInclude = "\(packageDir)/.vendor/mupdf/include"
let mupdfLib = "\(packageDir)/.vendor/mupdf/lib"

let strictConcurrencySettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "paper_term",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "PaperCore", targets: ["PaperCore"]),
        .library(name: "PaperLibrary", targets: ["PaperLibrary"]),
        .library(name: "AgentBridge", targets: ["AgentBridge"]),
        .library(name: "TerminalKit", targets: ["TerminalKit"]),
        .executable(name: "PaperTermApp", targets: ["PaperTermApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", revision: "02251de7ba9568b299058ab799e61adb4e068682"),
    ],
    targets: [
        .target(
            name: "CMuPDFShim",
            path: "Sources/CMuPDFShim",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I\(mupdfInclude)"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(mupdfLib)", "-lmupdf_all"]),
                .linkedLibrary("m"),
                .linkedLibrary("c++"),
            ]
        ),
        .target(
            name: "PaperCore",
            dependencies: ["CMuPDFShim"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PaperLibrary",
            dependencies: ["PaperCore"],
            swiftSettings: strictConcurrencySettings,
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "AgentBridge",
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "TerminalKit",
            dependencies: [
                "AgentBridge",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "GhosttyTheme", package: "libghostty-spm"),
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .executableTarget(
            name: "PaperTermApp",
            dependencies: [
                "PaperCore",
                "PaperLibrary",
                "AgentBridge",
                "TerminalKit",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PaperCoreTests",
            dependencies: ["PaperCore"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PaperLibraryTests",
            dependencies: ["PaperLibrary", "PaperCore"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "AgentBridgeTests",
            dependencies: ["AgentBridge"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "TerminalKitTests",
            dependencies: ["TerminalKit", "AgentBridge"],
            swiftSettings: strictConcurrencySettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
