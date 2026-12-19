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
        MeshService.shared.requestBadgePermission()
        let nav = UINavigationController(rootViewController: PublicChatViewController())
        if MeshService.shared.energyMode == .relay {
            nav.pushViewController(RelayDashboardViewController(), animated: false)
        }
        window.rootViewController = nav
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Prévenir les voisins qu'on quitte le mesh.
        MeshService.shared.announceLeave()
    }
}
