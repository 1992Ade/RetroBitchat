# RetroBitchat

<img src="docs/icon.png" width="96" align="right">

Client **compatible [bitchat](https://github.com/permissionlesstech/bitchat)** pour les anciens iPhone : **iOS 12.2 et plus**.

Il est pensé pour la communication ponctuelle en situation de crise, quand Internet est coupé. Les messages passent de téléphone en téléphone par Bluetooth (mesh, jusqu'à 7 sauts), et RetroBitchat parle avec les utilisateurs du bitchat officiel (iOS et Android).

> État : **squelette** (v0.1). La couche protocole est portée et testée. Le mesh Bluetooth arrive dans les prochaines versions.

## Installation

Une seule `.ipa` pour tous :

| Appareil | Méthode |
|---|---|
| iOS 12.2–13 jailbreaké | AppSync Unified |
| iOS 14.0 – 17.0 | TrollStore |
| iOS 17.1 et plus | utiliser le bitchat officiel de l'App Store, compatible avec RetroBitchat |

Les builds sont dans l'onglet **Actions** (artefact `RetroBitchat-ipa`) et dans les **Releases** pour les versions taguées.

## Fonctions par palier d'iOS

Un seul binaire. Chaque fonction s'active à l'exécution selon la version d'iOS et le matériel. La page **Capacités** de l'app montre ce qui est actif sur ton appareil.

| Palier | Fonctions |
|---|---|
| iOS 12 | mesh Bluetooth, chat public, DMs chiffrés (Noise), fragments, rattrapage (sync, courrier), mode relais seul, mode batterie, fichiers, vocaux, geohash et DMs Nostr, pont LoRa |
| iOS 13 | WebSocket natif, tâches d'arrière-plan BGTask |
| iOS 14 | images WebP natives, distance UWB (iPhone 11+) |
| iOS 16 | talkie-walkie système (expérimental) |

Hors périmètre : notifications push (pas d'APNs hors App Store), Tor, Wi-Fi Aware et Liquid Glass (iOS 26).

## Feuille de route

1. Paquets binaires et Noise (libsodium), validés par les vecteurs de test officiels
2. Mesh BLE : annonces, chat public, relais, arrière-plan
3. DMs chiffrés et fragments
4. Synchronisation (`requestSync`) et enveloppes courrier
5. Mode batterie et mode relais seul
6. Nostr : canaux geohash, DMs NIP-17
7. Fichiers, vocaux, pont LoRa (Meshtastic)

## Structure

- `Packages/BitchatCore` : couche protocole et Noise, portés depuis bitchat. Aucune dépendance iOS 13+ : crypto via [Monocypher](https://monocypher.org) (C, BSD-2/CC0, compilé depuis les sources) et CommonCrypto.
- `App/` : application UIKit (cible iOS 12).
- `docs/` : vecteurs de test officiels du format filaire.
- `project.yml` : projet Xcode généré par [XcodeGen](https://github.com/yonaskolb/XcodeGen).

## Compiler

```sh
brew install xcodegen ldid
xcodegen generate
swift test --package-path Packages/BitchatCore
```

La CI (`.github/workflows/build.yml`) compile l'app, vérifie qu'aucun framework iOS 13+ n'est lié en dur, signe avec `ldid` et produit l'`.ipa`.

## Licence

Domaine public ([Unlicense](LICENSE)), comme bitchat. Le code protocole provient de [permissionlesstech/bitchat](https://github.com/permissionlesstech/bitchat). Projet non officiel, sans lien avec les auteurs de bitchat.
