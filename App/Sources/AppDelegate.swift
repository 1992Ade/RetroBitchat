//
// AppDelegate.swift
// RetroBitchat
//
// Cycle de vie classique UIKit (pas de scènes : iOS 12).
//

import UIKit

@UIApplicationMain
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        MeshService.shared.start()
        window.rootViewController = UINavigationController(rootViewController: PublicChatViewController())
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Prévenir les voisins qu'on quitte le mesh.
        MeshService.shared.announceLeave()
    }
}
