// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "iDrug",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "iDrug", targets: ["iDrug"])
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "iDrug",
            path: "Sources/iDrug",
            exclude: [
                "Resources/Info.plist",
                "Resources/AppIcon.icns",
                "Resources/cores"
            ],
            resources: [
                .copy("Resources/assets")
            ]
        )
    ]
)
