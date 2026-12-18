//
// SettingsViewController.swift
// RetroBitchat
//
// Pseudo, identité, capacités de l'appareil.
//

import UIKit

final class SettingsViewController: UITableViewController {

    private enum Row: Int, CaseIterable { case nickname, energy, fingerprint, capabilities, journal, about }

    init() { super.init(style: .grouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Réglages"
        NotificationCenter.default.addObserver(self, selector: #selector(reload),
                                               name: .meshStateChanged, object: nil)
    }

    @objc private func reload() { tableView.reloadData() }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        Row.allCases.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        let mesh = MeshService.shared
        switch Row(rawValue: indexPath.row)! {
        case .nickname:
            cell.textLabel?.text = "Pseudo"
            cell.detailTextLabel?.text = mesh.nickname
            cell.accessoryType = .disclosureIndicator
        case .energy:
            cell.textLabel?.text = "Mode d'énergie"
            cell.detailTextLabel?.text = mesh.energyMode.title
            cell.accessoryType = .disclosureIndicator
        case .fingerprint:
            cell.textLabel?.text = "Mon empreinte"
            cell.detailTextLabel?.text = PeersViewController.shortFingerprint(mesh.fingerprint)
            cell.detailTextLabel?.font = UIFont(name: "Menlo", size: 14)
            cell.selectionStyle = .none
        case .capabilities:
            cell.textLabel?.text = "Capacités de cet appareil"
            cell.accessoryType = .disclosureIndicator
        case .journal:
            cell.textLabel?.text = "Journal de diagnostic"
            cell.accessoryType = .disclosureIndicator
        case .about:
            cell.textLabel?.text = "À propos"
            cell.accessoryType = .disclosureIndicator
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Row(rawValue: indexPath.row)! {
        case .nickname: editNickname()
        case .energy: chooseEnergyMode()
        case .fingerprint: break
        case .capabilities:
            navigationController?.pushViewController(CapabilitiesViewController(), animated: true)
        case .journal:
            navigationController?.pushViewController(DiagnosticsViewController(), animated: true)
        case .about:
            let alert = UIAlertController(
                title: "RetroBitchat",
                message: "Client compatible bitchat pour iOS 12.2 et plus. Projet non officiel.\nVotre identifiant mesh : \(MeshService.shared.myPeerID)",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        }
    }

    private func chooseEnergyMode() {
        let sheet = UIAlertController(title: "Mode d'énergie", message: nil, preferredStyle: .actionSheet)
        for mode in MeshService.EnergyMode.allCases {
            let title = (mode == MeshService.shared.energyMode ? "✓ " : "") + mode.title
            sheet.addAction(UIAlertAction(title: title, style: .default) { _ in
                MeshService.shared.setEnergyMode(mode)
                if mode == .relay {
                    self.navigationController?.pushViewController(RelayDashboardViewController(), animated: true)
                }
            })
        }
        sheet.message = MeshService.EnergyMode.allCases.map { "\($0.title) : \($0.explanation)" }.joined(separator: "\n\n")
        sheet.addAction(UIAlertAction(title: "Annuler", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = tableView
            pop.sourceRect = tableView.rectForRow(at: IndexPath(row: Row.energy.rawValue, section: 0))
        }
        present(sheet, animated: true)
    }

    private func editNickname() {
        let alert = UIAlertController(title: "Pseudo", message: "Visible par les appareils proches.",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.text = MeshService.shared.nickname
            field.autocapitalizationType = .none
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Annuler", style: .cancel))
        alert.addAction(UIAlertAction(title: "Enregistrer", style: .default) { _ in
            if let text = alert.textFields?.first?.text { MeshService.shared.setNickname(text) }
        })
        present(alert, animated: true)
    }
}
