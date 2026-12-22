// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "macha",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "macha", targets: ["Macha"]),
        .executable(name: "ha", targets: ["MachaCLI"]),
        .library(name: "MachaCore", targets: ["MachaCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.60.1"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/jedisct1/swift-sodium.git", exact: "0.12.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.1.0"),
    ],
    targets: [
        .target(
            name: "CBackupArchive",
            linkerSettings: [
                .linkedLibrary("archive"),
                .linkedLibrary("z"),
                .linkedLibrary("icucore"),
            ]),
        .target(
            name: "MachaCore",
            dependencies: [
                "CBackupArchive",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "Clibsodium", package: "swift-sodium"),
                .product(name: "Yams", package: "Yams"),
            ]
        ),
        .executableTarget(name: "Macha", dependencies: ["MachaCore"]),
        .executableTarget(name: "MachaCLI", dependencies: ["MachaCore"]),
        .testTarget(name: "MachaCoreTests", dependencies: ["MachaCore"]),
        .testTarget(name: "MachaTests", dependencies: ["Macha", "MachaCore"]),
    ]
)
