// swift-tools-version: 5.9
//
// BitchatCore — couche protocole de RetroBitchat.
// Portée depuis BitFoundation (permissionlesstech/bitchat, domaine public)
// avec une cible minimale iOS 12 : aucune dépendance à CryptoKit,
// Observation, AttributedString ou async/await.

import PackageDescription

let package = Package(
    name: "BitchatCore",
    platforms: [
        .iOS("12.2"),  // runtime Swift intégré à iOS à partir de 12.2
        // Les tests tournent sur l'hôte macOS de la CI (Swift Testing).
        .macOS(.v10_15)
    ],
    products: [
        .library(name: "BitchatCore", targets: ["BitchatCore"])
    ],
    targets: [
        .target(
            name: "BitchatCore",
            path: "Sources/BitchatCore"
        ),
        .testTarget(
            name: "BitchatCoreTests",
            dependencies: ["BitchatCore"],
            path: "Tests/BitchatCoreTests"
        )
    ]
)
