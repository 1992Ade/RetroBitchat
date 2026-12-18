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
        // libsecp256k1 v0.7.1 (MIT), vendorisé comme dans bitchat : Schnorr (BIP-340) et ECDH pour Nostr.
        .target(
            name: "CLibSecp256k1",
            path: "Sources/CLibSecp256k1",
            exclude: ["COPYING", "PROVENANCE.md"],
            sources: [
                "secp256k1_wrapper.c",
                "src/precomputed_ecmult.c",
                "src/precomputed_ecmult_gen.c"
            ],
            publicHeadersPath: "include",
            cSettings: [
                .define("ECMULT_WINDOW_SIZE", to: "8"),
                .define("COMB_BLOCKS", to: "2"),
                .define("COMB_TEETH", to: "5"),
                .define("ENABLE_MODULE_EXTRAKEYS"),
                .define("ENABLE_MODULE_SCHNORRSIG"),
                .define("ENABLE_MODULE_ECDH")
            ]
        ),
        .target(
            name: "BitchatCore",
            dependencies: ["CMonocypher", "CLibSecp256k1"],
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
