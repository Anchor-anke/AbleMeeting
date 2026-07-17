// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AbleMeeting",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "AbleMeeting",
            targets: ["AbleMeeting"]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/microsoft/onnxruntime-swift-package-manager.git",
            from: "1.24.2"
        )
    ],
    targets: [
        .executableTarget(
            name: "AbleMeeting",
            dependencies: [
                .product(
                    name: "onnxruntime",
                    package: "onnxruntime-swift-package-manager"
                )
            ],
            path: "Sources/AbleMeeting",
            resources: [
                .copy("Resources")
            ]
        ),
        .testTarget(
            name: "AbleMeetingTests",
            dependencies: ["AbleMeeting"],
            path: "Tests/AbleMeetingTests"
        )
    ]
)
