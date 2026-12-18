//
// Capabilities.swift
// RetroBitchat
//
// Fonctions activées par palier d'iOS. Un seul binaire (cible iOS 12) :
// chaque fonction se décide à l'exécution avec #available et des tests
// matériels. Aucun framework récent n'est lié en dur, pour que dyld
// charge l'app sur iOS 12.
//

import UIKit

struct Capability {
    enum State {
        case active
        case fallback(String)      // marche, mais par une voie de repli
        case unavailable(String)   // pas sur cet appareil
        case planned               // pas encore implémentée
    }

    let title: String
    let minimumOS: String
    let state: State
}

enum Capabilities {

    static var osVersionString: String {
        "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    static func all() -> [Capability] {
        var list: [Capability] = []

        // Palier iOS 12 : le cœur de la communication de crise.
        list.append(Capability(title: "Mesh Bluetooth (chat public, relais)", minimumOS: "12.2", state: .active))
        list.append(Capability(title: "Messages privés chiffrés (Noise)", minimumOS: "12.2", state: .active))
        list.append(Capability(title: "Photos et messages vocaux", minimumOS: "12.2", state: .active))
        list.append(Capability(title: "Rattrapage des messages (sync, courrier)", minimumOS: "12.2", state: .active))
        list.append(Capability(title: "Mode relais seul / économie batterie", minimumOS: "12.2", state: .active))
        list.append(Capability(title: "Canaux geohash et DMs Nostr", minimumOS: "12.2", state: .active))

        // WebSocket : natif iOS 13+, sinon bibliothèque embarquée.
        if #available(iOS 13.0, *) {
            list.append(Capability(title: "WebSocket (Nostr)", minimumOS: "13", state: .active))
        } else {
            list.append(Capability(title: "WebSocket (Nostr)", minimumOS: "13",
                                   state: .fallback("bibliothèque embarquée")))
        }

        // Tâches d'arrière-plan planifiées.
        if #available(iOS 13.0, *) {
            list.append(Capability(title: "Tâches d'arrière-plan (BGTask)", minimumOS: "13", state: .active))
        } else {
            list.append(Capability(title: "Tâches d'arrière-plan (BGTask)", minimumOS: "13",
                                   state: .fallback("fetch d'arrière-plan classique")))
        }

        // Images WebP envoyées par les autres clients.
        if #available(iOS 14.0, *) {
            list.append(Capability(title: "Images WebP", minimumOS: "14", state: .active))
        } else {
            list.append(Capability(title: "Images WebP", minimumOS: "14",
                                   state: .fallback("décodeur libwebp embarqué")))
        }

        // UWB : iOS 14 + puce U1 (iPhone 11 et suivants).
        list.append(Capability(title: "Distance UWB entre pairs", minimumOS: "14", state: uwbState()))

        // PushToTalk système : iOS 16, réception en arrière-plan liée à APNs.
        if #available(iOS 16.0, *) {
            list.append(Capability(title: "Talkie-walkie système", minimumOS: "16",
                                   state: .fallback("expérimental, app ouverte")))
        } else {
            list.append(Capability(title: "Talkie-walkie système", minimumOS: "16",
                                   state: .unavailable("iOS trop ancien")))
        }

        return list
    }

    private static func uwbState() -> Capability.State {
        guard #available(iOS 14.0, *) else { return .unavailable("iOS trop ancien") }
        // Résolu dynamiquement : NearbyInteraction n'est pas lié au binaire.
        guard let cls = NSClassFromString("NISession") as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("isSupported")),
              let supported = cls.value(forKey: "isSupported") as? Bool else {
            return .unavailable("framework absent")
        }
        return supported ? .planned : .unavailable("pas de puce U1")
    }
}
