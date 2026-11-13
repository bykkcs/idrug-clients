// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "iDrug",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "iDrug", targets: ["iDrug"]),
        .executable(name: "idrug-vpn-helper", targets: ["idrug-vpn-helper"])
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "iDrug",
            path: "Sources/iDrug",
            exclude: [
                "Resources/Info.plist",
                "Resources/AppIcon.icns",
                "Resources/cores",
                "Resources/pw.idrug.vpn.helper.plist"
            ],
            resources: [
                .copy("Resources/assets")
            ]
        ),
        .executableTarget(
            name: "idrug-vpn-helper",
            path: "Sources/Helper"
        )
    ]
)
