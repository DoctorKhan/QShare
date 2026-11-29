// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FerryKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FerryKit", targets: ["FerryKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0"),
    ],
    targets: [
        .target(
            name: "FerryKit",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        .testTarget(name: "FerryKitTests", dependencies: ["FerryKit"]),
    ]
)
