//
// RelayDashboardViewController.swift
// RetroBitchat
//
// Écran du mode « relais seul » : un vieil iPhone branché, posé en hauteur,
// qui ne sert qu'à prolonger le mesh. Gros chiffres lisibles de loin,
// fond sombre pour limiter la consommation sur écran OLED et l'éblouissement.
//

import UIKit

final class RelayDashboardViewController: UIViewController {

    private let stack = UIStackView()
    private let linksLabel = UILabel()
    private let peersLabel = UILabel()
    private let relayedLabel = UILabel()
    private let mailLabel = UILabel()
    private let batteryLabel = UILabel()
    private var refreshTimer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Mode relais"
        view.backgroundColor = .black
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Quitter", style: .plain,
                                                            target: self, action: #selector(leaveRelayMode))

        stack.axis = .vertical
        stack.spacing = 18
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
        ])
        for label in [linksLabel, peersLabel, relayedLabel, mailLabel, batteryLabel] {
            label.textColor = UIColor(red: 0.16, green: 1.0, blue: 0.55, alpha: 1)
            label.font = UIFont(name: "Menlo-Bold", size: 26) ?? .boldSystemFont(ofSize: 26)
            label.textAlignment = .center
            label.numberOfLines = 0
            stack.addArrangedSubview(label)
        }
        batteryLabel.font = UIFont(name: "Menlo", size: 16) ?? .systemFont(ofSize: 16)
        UIDevice.current.isBatteryMonitoringEnabled = true

        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .meshStateChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .meshPeersChanged, object: nil)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    deinit { refreshTimer?.invalidate() }

    @objc private func refresh() {
        let mesh = MeshService.shared
        linksLabel.text = "\(mesh.linkCount) lien(s) direct(s)"
        peersLabel.text = "\(mesh.peers.count) pair(s) sur le mesh"
        relayedLabel.text = "\(mesh.relayedCount) paquet(s) relayé(s)"
        mailLabel.text = "\(mesh.carriedMailCount) courrier(s) porté(s)"
        let level = UIDevice.current.batteryLevel
        let state = UIDevice.current.batteryState
        let pct = level >= 0 ? "\(Int(level * 100)) %" : "?"
        let charging = (state == .charging || state == .full) ? "en charge" : "sur batterie"
        batteryLabel.text = "Batterie \(pct) · \(charging)\nL'écran reste allumé dans ce mode."
    }

    @objc private func leaveRelayMode() {
        MeshService.shared.setEnergyMode(.normal)
        navigationController?.popToRootViewController(animated: true)
    }
}
