// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KikiDownloader",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "KikiDownloader", targets: ["KikiDownloader"]),
        .executable(name: "KikiBrowserHost", targets: ["KikiBrowserHost"])
    ],
    dependencies: [
        .package(url: "https://github.com/21-DOT-DEV/swift-secp256k1.git", exact: "0.17.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.2")
    ],
    targets: [
        .target(name: "KikiCore"),
        .executableTarget(name: "KikiDownloader", dependencies: [
            "KikiCore",
            .product(name: "secp256k1", package: "swift-secp256k1"),
            .product(name: "Sparkle", package: "Sparkle")
        ], resources: [.copy("ProviderIcons")]),
        .executableTarget(name: "KikiBrowserHost", dependencies: ["KikiCore"]),
        .testTarget(name: "KikiCoreTests", dependencies: ["KikiCore", "KikiDownloader"])
    ]
)
