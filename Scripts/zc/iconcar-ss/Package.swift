// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SSIconCar",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        // An xtool project should contain exactly one library product,
        // representing the main app.
        .library(
            name: "SSIconCar",
            targets: ["SSIconCar"]
        ),
    ],
    targets: [
        .target(
            name: "SSIconCar",
            resources: [
                .process("Resources")
            ]
        ),
    ]
)
