//
// PeersViewController.swift
// RetroBitchat
//
// Pairs connus sur le mesh (annonces vérifiées) et conversations privées.
// Toucher un pair ouvre la conversation chiffrée.
//

import UIKit
import BitchatCore

final class PeersViewController: UITableViewController {

    private struct Row {
        let peerID: PeerID
        let nickname: String
        let detail: String
        let unread: Bool
        let online: Bool
    }

    private var rows: [Row] = []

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
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(reload), name: .meshPeersChanged, object: nil)
        nc.addObserver(self, selector: #selector(reload), name: .meshPrivateChanged, object: nil)
        reload()
    }

    @objc private func reload() {
        let mesh = MeshService.shared
        var result: [Row] = []
        var seen: Set<String> = []
        for peer in mesh.peers {
            seen.insert(peer.peerID.id)
            let age = ageFormatter.string(from: Date().timeIntervalSince(peer.lastSeen)) ?? "?"
            result.append(Row(peerID: peer.peerID, nickname: peer.nickname,
                              detail: "vu il y a \(age) · \(Self.shortFingerprint(peer.fingerprint))",
                              unread: mesh.unreadPeers.contains(peer.peerID.id), online: true))
        }
        // Conversations avec des pairs qui ne sont plus à portée.
        for (key, messages) in mesh.conversations where !seen.contains(key) {
            guard let last = messages.last else { continue }
            result.append(Row(peerID: last.peerID, nickname: last.peerNickname,
                              detail: "hors de portée · dernier message : \(last.text.prefix(30))",
                              unread: mesh.unreadPeers.contains(key), online: false))
        }
        rows = result
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(1, rows.count)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        "Touchez un pair pour lui écrire en privé (chiffré de bout en bout). Comparez l'empreinte de vive voix pour être sûr de la personne."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        guard !rows.isEmpty else {
            cell.textLabel?.text = "Personne à proximité pour l'instant"
            cell.textLabel?.textColor = .gray
            cell.selectionStyle = .none
            return cell
        }
        let row = rows[indexPath.row]
        cell.textLabel?.text = (row.unread ? "● " : "") + row.nickname
        cell.textLabel?.textColor = row.online ? .black : .gray
        cell.detailTextLabel?.text = row.detail
        cell.detailTextLabel?.textColor = .gray
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !rows.isEmpty else { return }
        navigationController?.pushViewController(PrivateChatViewController(peerID: rows[indexPath.row].peerID),
                                                 animated: true)
    }

    static func shortFingerprint(_ hex: String) -> String {
        // 4 groupes de 4 : assez pour comparer à l'oral.
        let chars = Array(hex.prefix(16))
        return stride(from: 0, to: chars.count, by: 4)
            .map { String(chars[$0..<min($0 + 4, chars.count)]) }
            .joined(separator: " ")
    }
}
