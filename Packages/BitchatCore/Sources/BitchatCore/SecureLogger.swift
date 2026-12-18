//
// SecureLogger.swift
// BitchatCore (RetroBitchat)
//
// Remplaçant minimal de BitLogger (amont), basé sur os_log (iOS 10+).
// Les messages ne contiennent jamais de contenu de message ni de clé.
//

import Foundation
import os.log

enum SecureLogger {
    enum Category: String {
        case security, session, noise, encryption, keychain, mesh, sync

        var log: OSLog { OSLog(subsystem: "retrobitchat.core", category: rawValue) }
    }

    static func debug(_ message: @autoclosure () -> String, category: Category) {
        #if DEBUG
        os_log("%{public}@", log: category.log, type: .debug, message())
        #endif
    }

    static func info(_ message: @autoclosure () -> String, category: Category) {
        os_log("%{public}@", log: category.log, type: .info, message())
    }

    static func warning(_ message: @autoclosure () -> String, category: Category) {
        os_log("%{public}@", log: category.log, type: .default, message())
    }

    static func error(_ message: @autoclosure () -> String, category: Category) {
        os_log("%{public}@", log: category.log, type: .error, message())
    }
}
