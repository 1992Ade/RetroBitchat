#!/usr/bin/env python3
"""Prépare le banc d'interopérabilité dans la CI :
- official-retro/ : copie de Packages/BitchatCore sans Nostr ni libsecp256k1
  (l'officiel embarque déjà une cible CLibSecp256k1, même nom) ;
- official/Package.swift : BitchatCore et BitLogger ajoutés aux tests ;
- le test copié dans official/bitchatTests/RetroInterop/.
"""
import pathlib, re, shutil, sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
retro = root / "official-retro"
official = root / "official"

(retro / "Package.swift").write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "BitchatCore",
    platforms: [.iOS("12.2"), .macOS(.v10_15)],
    products: [.library(name: "BitchatCore", targets: ["BitchatCore"])],
    targets: [
        .target(name: "CMonocypher", path: "Sources/CMonocypher", exclude: ["LICENCE.md", "VERSION"]),
        .target(name: "BitchatCore", dependencies: ["CMonocypher"], path: "Sources/BitchatCore"),
    ]
)
''')

pkg = official / "Package.swift"
text = pkg.read_text()
anchor = '.package(path: "localPackages/BitSecp256k1")'
assert anchor in text, "ancre des dépendances introuvable"
text = text.replace(anchor, anchor + ',\n        .package(path: "../official-retro")', 1)
m = re.search(r'\.testTarget\(\s*name: "bitchatTests",\s*dependencies: \[(.*?)\]', text, re.S)
assert m, "cible bitchatTests introuvable"
deps = m.group(1).rstrip()
new_deps = deps + ',\n                .product(name: "BitchatCore", package: "official-retro"),\n                .product(name: "BitLogger", package: "BitLogger")\n            '
text = text[:m.start(1)] + new_deps + text[m.end(1):]
pkg.write_text(text)

dest = official / "bitchatTests" / "RetroInterop"
dest.mkdir(parents=True, exist_ok=True)
shutil.copy(root / "ci" / "interop" / "RetroInteropTests.swift", dest / "RetroInteropTests.swift")
print("banc prêt")
