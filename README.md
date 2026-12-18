# RetroBitchat

<img src="docs/icon.png" width="96" align="right">

Client **compatible [bitchat](https://github.com/permissionlesstech/bitchat)** pour les anciens iPhone : **iOS 12.2 et plus**.

Il est pensé pour la communication ponctuelle en situation de crise, quand Internet est coupé. Les messages passent de téléphone en téléphone par Bluetooth (mesh, jusqu'à 7 sauts), et RetroBitchat parle avec les utilisateurs du bitchat officiel (iOS et Android).

> État : **v0.7** — toutes les fonctions de base sont écrites et testées automatiquement (238 tests). Elles restent **à valider sur de vrais appareils**, notamment face au bitchat officiel.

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

## Fonctions

| Fonction | État |
|---|---|
| Mesh Bluetooth : annonces signées, salon public, relais (TTL 7), fragments | ✅ |
| Messages privés chiffrés (Noise XX), accusés reçu / lu | ✅ |
| Rattrapage des messages manqués (REQUEST_SYNC, filtre GCS) | ✅ |
| Courrier porté à la main pour un destinataire absent (Noise X) | ✅ |
| Modes d'énergie : normal, économie, relais seul (tableau de bord) | ✅ |
| Canaux par zone et messages privés en ligne (Nostr, NIP-17) | 🧪 présent, non prioritaire (voir ci-dessous) |
| Photos et messages vocaux (public et privé) | ✅ |
| Bluetooth en arrière-plan (restauration par iOS) | ✅ |
| Rattrapage des photos et vocaux manqués | ✅ |
| Pont LoRa (boîtier Meshtastic) | ⏸ mis de côté |
| Tor (masquer l'IP en mode en ligne) | ⏸ plus tard |

Vérifié par des tests automatiques sur le format de bitchat : vecteurs officiels Noise et du format filaire, vecteurs indépendants pour Ed25519, Schnorr (BIP-340), NIP-01 et NIP-44, simulations de réseau à plusieurs sauts avec des liens de 182 octets (iPhone 5s).

## Choix : le hors-ligne d'abord

RetroBitchat vise la **communication ponctuelle en situation de crise, quand Internet est coupé**. La priorité est donc le mesh Bluetooth, qui ne dépend d'aucune infrastructure et n'expose aucune adresse IP.

Le mode en ligne (Nostr) existe mais reste secondaire, car il coûte cher sur les anciens iOS :

- **pas de WebSocket natif sur iOS 12** : il a fallu un client RFC 6455 maison ;
- **pas de CryptoKit avant iOS 13** : secp256k1, ChaCha20 et les enveloppes NIP-17 sont compilés depuis les sources ;
- **l'adresse IP est visible des relais**. bitchat la masque avec Tor intégré à l'app, mais Tor pèse environ 20 Mo et beaucoup de mémoire, ce qui est lourd pour un iPhone 5s (1 Go de RAM). Deux pistes pour plus tard : un démon `tor` sur appareil jailbreaké (proxy local) ou Tor intégré à l'app.

Le pont LoRa (Meshtastic) est mis de côté : il demande un boîtier dédié.

## Structure

- `Packages/BitchatCore` : couche protocole et Noise, portés depuis bitchat. Aucune dépendance iOS 13+ : crypto via [Monocypher](https://monocypher.org) (BSD-2/CC0), libsecp256k1 (MIT) et CommonCrypto, compilés depuis les sources.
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
