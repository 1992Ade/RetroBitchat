//
// HomeViewController.swift
// RetroBitchat
//
// Écran d'accueil provisoire : état du projet et page des capacités.
//

import UIKit
import BitchatCore

final class HomeViewController: UITableViewController {

    private enum Row: CaseIterable {
        case capabilities, about

        var title: String {
            switch self {
            case .capabilities: return "Capacités de cet appareil"
            case .about: return "À propos"
            }
        }
    }

    init() { super.init(style: .grouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "RetroBitchat"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        Row.allCases.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        "Client compatible bitchat pour iOS 12 et plus. Le mesh Bluetooth arrive dans les prochaines versions."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        cell.textLabel?.text = Row.allCases[indexPath.row].title
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Row.allCases[indexPath.row] {
        case .capabilities:
            navigationController?.pushViewController(CapabilitiesViewController(), animated: true)
        case .about:
            let alert = UIAlertController(
                title: "RetroBitchat",
                message: "Protocole bitchat (permissionlesstech/bitchat), porté pour les anciens iOS.\nTaille max d'un fichier sur le mesh : \(FileTransferLimits.maxPayloadBytes / 1024) Ko.",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        }
    }
}
