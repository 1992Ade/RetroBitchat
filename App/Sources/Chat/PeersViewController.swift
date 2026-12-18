//
// PeersViewController.swift
// RetroBitchat
//
// Pairs connus sur le mesh (annonces vérifiées), directs ou relayés.
//

import UIKit
import BitchatCore

final class PeersViewController: UITableViewController {

    private let ageFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.maximumUnitCount = 1
        return f
    }()

    init() { super.init(style: .grouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Pairs"
        NotificationCenter.default.addObserver(self, selector: #selector(reload),
                                               name: .meshPeersChanged, object: nil)
    }

    @objc private func reload() { tableView.reloadData() }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(1, MeshService.shared.peers.count)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        "Identité vérifiée par signature. Comparez l'empreinte de vive voix pour être sûr de la personne."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.selectionStyle = .none
        let peers = MeshService.shared.peers
        guard !peers.isEmpty else {
            cell.textLabel?.text = "Personne à proximité pour l'instant"
            cell.textLabel?.textColor = .gray
            return cell
        }
        let peer = peers[indexPath.row]
        cell.textLabel?.text = peer.nickname
        let age = ageFormatter.string(from: Date().timeIntervalSince(peer.lastSeen)) ?? "?"
        cell.detailTextLabel?.text = "vu il y a \(age) · \(Self.shortFingerprint(peer.fingerprint))"
        cell.detailTextLabel?.textColor = .gray
        return cell
    }

    static func shortFingerprint(_ hex: String) -> String {
        // 4 groupes de 4 : assez pour comparer à l'oral.
        let chars = Array(hex.prefix(16))
        return stride(from: 0, to: chars.count, by: 4)
            .map { String(chars[$0..<min($0 + 4, chars.count)]) }
            .joined(separator: " ")
    }
}
