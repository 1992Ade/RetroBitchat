# RetroBitchat

<img src="docs/icon.png" width="96" align="right">

Client **compatible [bitchat](https://github.com/permissionlesstech/bitchat)** pour les anciens iPhone : **iOS 12.2 et plus**.

Conçu pour communiquer **en situation de crise, quand Internet est coupé**. Les messages passent de téléphone en téléphone par Bluetooth (mesh, jusqu'à 7 sauts), sans serveur ni réseau mobile, et RetroBitchat échange avec les utilisateurs de l'app bitchat officielle.

> **Version 1.2.** Projet non officiel, sans lien avec les auteurs de bitchat.

## Installation

Une seule `.ipa` pour tous les appareils, dans les [Releases](../../releases) :

| Appareil | Méthode |
|---|---|
| iOS 12.2 – 13 jailbreaké | AppSync Unified |
| iOS 14.0 – 17.0 | TrollStore |
| iOS 17.1 et plus | utilisez le bitchat officiel de l'App Store, compatible avec RetroBitchat |

## Ce qui fonctionne

**Mesh Bluetooth (hors ligne)**
- Salon public avec les appareils proches, relais automatique jusqu'à 7 sauts.
- Annonces et messages signés (Ed25519), identité vérifiable par empreinte.
- Messages privés chiffrés de bout en bout (Noise XX), accusés reçu et lu.
- Photos et messages vocaux, en public ou en privé (chiffrés en privé), avec accusés de réception.
- Rattrapage automatique des messages, photos et vocaux manqués quand deux téléphones se croisent.
- Courrier porté à la main : un message privé pour quelqu'un hors de portée est confié aux voisins, qui le remettent en le croisant. Ils ne peuvent pas le lire.
- Fonctionne en arrière-plan : si iOS ferme l'app, il la relance au prochain événement Bluetooth.
- Modes d'énergie : normal, économie de batterie, et relais seul (vieil iPhone branché et posé en hauteur, avec tableau de bord).
- Journal de diagnostic intégré (Réglages), pour comprendre un problème sur le terrain.

**Compatibilité avec l'officiel** : même format binaire, mêmes règles de relais, de fragmentation et de chiffrement, même preuve de capacité pour les médias privés chiffrés.

## Ce qui n'est pas implémenté

| Fonction de bitchat | Statut | Pourquoi |
|---|---|---|
| Tor (masquer l'adresse IP en ligne) | ⏸ plus tard | Intégré à l'app, Tor pèse environ 20 Mo et beaucoup de mémoire pour un iPhone 5s (1 Go). Piste retenue pour plus tard : un démon `tor` sur appareil jailbreaké, ou Tor intégré. |
| Mode en ligne (Nostr) | 🧪 présent, non prioritaire | Canaux par zone et messages privés dans ces canaux. Sans Tor, l'adresse IP est visible des relais, donc ce mode n'est pas mis en avant. |
| Messages privés en ligne entre favoris du mesh | ❌ | Dépend du système de favoris de bitchat, non porté. |
| Notifications push | ❌ | Nécessitent un profil Apple (App Store). Inutile hors ligne : on consulte l'app. |
| Pont LoRa (boîtier Meshtastic) | ⏸ mis de côté | Demande un matériel dédié. |
| Talkie-walkie en direct, Wi-Fi Aware, distance UWB | ❌ | API ou matériel récents (iOS 16 à 26). |
| Groupes, tableau d'affichage, prékeys, vouch, paiements Cashu | ❌ | Non prioritaires pour la communication de crise. Ces paquets sont quand même relayés pour les autres utilisateurs. |

## Pourquoi le hors-ligne d'abord

Le scénario visé est une communication ponctuelle quand Internet est coupé. Le mesh Bluetooth ne dépend d'aucune infrastructure et n'expose aucune adresse IP.

Le mode en ligne coûte cher sur les anciens iOS : pas de WebSocket natif sur iOS 12 (client écrit à la main), pas de CryptoKit avant iOS 13 (secp256k1, ChaCha20 et les enveloppes NIP-17 compilés depuis les sources), et une adresse IP visible des relais tant que Tor n'est pas intégré.

## Fonctions par version d'iOS

Un seul binaire. Chaque fonction s'active selon la version d'iOS et le matériel. Réglages › Capacités montre ce qui est actif sur votre appareil.

| Version | Ajouts |
|---|---|
| iOS 12.2 | tout le mesh Bluetooth, messages privés, photos et vocaux, rattrapage, courrier, modes d'énergie |
| iOS 13 | WebSocket natif, tâches d'arrière-plan BGTask |
| iOS 14 | images WebP natives, distance UWB (iPhone 11 et suivants) |

## Vérifications

Tests automatiques à chaque build :
- vecteurs officiels de bitchat (Noise, format filaire, courrier) ;
- vecteurs indépendants pour Ed25519, Schnorr (BIP-340), NIP-01 et NIP-44 ;
- simulations de réseau à plusieurs sauts avec des liens de 182 octets (iPhone 5s) : relais, fragments, messages privés, rattrapage, courrier, fichiers.

La CI vérifie aussi que le binaire cible bien iOS 12.2 et qu'aucun framework iOS 13+ n'est lié en dur.

## Structure

- `Packages/BitchatCore` : protocole, Noise, mesh, synchronisation, Nostr. Code porté de bitchat, sans dépendance iOS 13+ : [Monocypher](https://monocypher.org) (BSD-2/CC0), libsecp256k1 (MIT) et CommonCrypto, compilés depuis les sources.
- `App/` : application UIKit.
- `docs/` : vecteurs de test officiels.
- `project.yml` : projet Xcode généré par [XcodeGen](https://github.com/yonaskolb/XcodeGen).

## Compiler

```sh
brew install xcodegen ldid
xcodegen generate
swift test --package-path Packages/BitchatCore
```

Pousser un tag `v*` publie automatiquement l'`.ipa` dans les Releases.

## Licence

Domaine public ([Unlicense](LICENSE)), comme bitchat. Le code protocole provient de [permissionlesstech/bitchat](https://github.com/permissionlesstech/bitchat).
