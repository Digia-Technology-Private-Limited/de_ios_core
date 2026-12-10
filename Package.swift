// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DigiaEngage",
    platforms: [
        .iOS(.v15),
    ],
    products: [
        .library(
            name: "DigiaEngage",
            targets: ["DigiaEngage"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/airbnb/lottie-spm.git", from: "4.5.0"),
        .package(url: "https://github.com/SDWebImage/SDWebImageSwiftUI.git", from: "3.1.4"),
        .package(url: "https://github.com/SDWebImage/SDWebImageSVGCoder.git", from: "1.8.0"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing.git", from: "1.18.0"),
        // TODO(split-pin): the local engine checkout until DigiaVideoEngine is tagged and published.
        .package(name: "DigiaVideoEngine", path: "../media-cache"),
    ],
    targets: [
        // Objective-C only: the one `+load` that starts the launch splash hook. Swift cannot define it.
        .target(
            name: "DigiaEngageSplashLoader",
            path: "Sources/DigiaEngageSplashLoader"
        ),
        .target(
            name: "DigiaEngage",
            dependencies: [
                "DigiaEngageSplashLoader",
                .product(name: "Lottie", package: "lottie-spm"),
                .product(name: "SDWebImageSwiftUI", package: "SDWebImageSwiftUI"),
                .product(name: "SDWebImageSVGCoder", package: "SDWebImageSVGCoder"),
                .product(name: "DigiaVideoEngine", package: "DigiaVideoEngine"),
            ],
            path: "Sources/DigiaEngage",
            resources: [
                .process("Resources"),
            ]
        ),
        .testTarget(
            name: "DigiaEngageTests",
            dependencies: [
                "DigiaEngage",
                .product(name: "DigiaVideoEngine", package: "DigiaVideoEngine"),
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            path: "Tests/DigiaEngageTests"
        ),
    ]
)
