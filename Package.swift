// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "JDogo",
    platforms: [.macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v8)],
    products: [
        .library(name: "JDogo", targets: ["JDogo"]),
    ],
    targets: [
        .target(name: "JDogo"),
        .testTarget(name: "JDogoTests", dependencies: ["JDogo"]),
        // The Swift side of the cross-language fuzzers in the jdogo hub (not a product).
        .executableTarget(name: "JDogoFuzzBridge", dependencies: ["JDogo"], path: "Tools/FuzzBridge"),
        // The Swift side of the cross-language codec benchmark in the jdogo hub (not a product).
        .executableTarget(name: "JDogoBench", dependencies: ["JDogo"], path: "Tools/Bench"),
    ]
)
