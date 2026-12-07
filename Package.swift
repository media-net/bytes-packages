// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BytesSDK",
    platforms: [
        .iOS(.v15),
    ],
    products: [
        .library(
            name: "BytesSDK",
            targets: ["BytesSDK"]
        ),
        .library(
            name: "BytesAdSourceMediaNet",
            targets: ["BytesAdSourceMediaNet"]
        ),
    ],
    dependencies: [
        // The ad source links the Media.net Ad SDK (and GoogleMobileAds
        // transitively) plus the Media.net renderer. Generated from
        // bytes-sdk-ios/Package.swift — do not edit by hand.
        .package(url: "https://github.com/media-net/medianetadsdk-dist", from: "1.1.0"),
        .package(url: "https://github.com/media-net/ios-packages", from: "1.1.2"),
    ],
    targets: [
        .binaryTarget(
            name: "BytesSDK",
            url: "https://github.com/media-net/bytes-packages/releases/download/v1.1.2/BytesSDK-1.1.2.xcframework.zip",
            checksum: "7bd5a4ec5350419cdec3e5957a89e5b0ba6f0a902958be87e1c4234714a38c8f"
        ),
        // Media.net ad source — thin glue shipped as source. Mirrors the
        // adapter target in bytes-sdk-ios: depends on the core binary plus the
        // Media.net products it links (a binaryTarget cannot carry those).
        .target(
            name: "BytesAdSourceMediaNet",
            dependencies: [
                "BytesSDK",
                .product(name: "MediaNetAdSDK", package: "medianetadsdk-dist"),
                .product(name: "MediaNetRendererAdSDK", package: "ios-packages"),
            ],
            path: "Sources/BytesAdSourceMediaNet"
        ),
    ]
)
