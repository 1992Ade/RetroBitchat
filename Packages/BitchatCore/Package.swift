// swift-tools-version: 5.9
//
// BitchatCore — couche protocole de RetroBitchat.
// Portée depuis BitFoundation (permissionlesstech/bitchat, domaine public)
// avec une cible minimale iOS 12 : aucune dépendance à CryptoKit,
// Observation, AttributedString ou async/await.
// Crypto : Monocypher (C, embarqué) + CommonCrypto.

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
        // Monocypher (BSD-2 / CC0) : X25519, ChaCha20-Poly1305 IETF, Ed25519.
        // Compilé depuis les sources, donc pour la même cible minimale que l'app.
        .target(
            name: "CMonocypher",
            path: "Sources/CMonocypher",
            exclude: ["LICENCE.md", "VERSION"]
        ),
        .target(
            name: "BitchatCore",
            dependencies: ["CMonocypher"],
            path: "Sources/BitchatCore"
        ),
        .testTarget(
            name: "BitchatCoreTests",
            dependencies: ["BitchatCore"],
            path: "Tests/BitchatCoreTests",
            resources: [.copy("NoiseTestVectors.json")]
        )
    ]
)
