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
        // The engine's SwiftPM version is its plain SemVer tag (X.Y.Z); its video-engine-X.Y.Z tag is the
        // CocoaPods one. A URL package's identity is its repository name.
        .package(url: "https://github.com/Digia-Technology-Private-Limited/de-ios-media-cache.git", exact: "1.1.0"),
    ],
    targets: [
        // Objective-C only: the one `+load` that starts the launch splash hook. Swift cannot define it.
        .target(
            name: "DigiaEngageSplashLoader",
            path: "Sources/DigiaEngageSplashLoader"
        ),
        .target(
            name: "DigiaEngageObjC",
            path: "Sources/DigiaEngageObjC",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DigiaEngage",
            dependencies: [
                "DigiaEngageObjC",
                "DigiaEngageSplashLoader",
                .product(name: "Lottie", package: "lottie-spm"),
                .product(name: "SDWebImageSwiftUI", package: "SDWebImageSwiftUI"),
                .product(name: "SDWebImageSVGCoder", package: "SDWebImageSVGCoder"),
                .product(name: "DigiaVideoEngine", package: "de-ios-media-cache"),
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
                .product(name: "DigiaVideoEngine", package: "de-ios-media-cache"),
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            path: "Tests/DigiaEngageTests"
        ),
    ]
)
