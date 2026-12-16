// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "macha",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "macha", targets: ["Macha"]),
        .library(name: "MachaCore", targets: ["MachaCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.60.1")
    ],
    targets: [
        .target(
            name: "MachaCore",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization")
            ]
        ),
        .executableTarget(name: "Macha", dependencies: ["MachaCore"]),
        .testTarget(name: "MachaCoreTests", dependencies: ["MachaCore"]),
        .testTarget(name: "MachaTests", dependencies: ["Macha", "MachaCore"])
    ]
)
