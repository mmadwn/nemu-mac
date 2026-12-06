// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Nemu",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "nemuctl", targets: ["nemuctl"]),
        .executable(name: "NemuApp", targets: ["NemuApp"]),
        .library(name: "NemuCore", targets: ["NemuCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/grpc/grpc-swift.git", exact: "1.24.2"),
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.28.2"),
    ],
    targets: [
        .target(
            name: "NemuCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "NemuGRPC",
            dependencies: [
                .product(name: "GRPC", package: "grpc-swift"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "nemuctl",
            dependencies: ["NemuCore", "NemuGRPC"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "NemuApp",
            dependencies: ["NemuCore", "NemuGRPC"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
