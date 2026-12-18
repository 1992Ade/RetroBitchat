//
// CapabilitiesViewController.swift
// RetroBitchat
//
// Liste ce qui est actif selon la version d'iOS et le matériel.
//

import UIKit

final class CapabilitiesViewController: UITableViewController {

    private let items = Capabilities.all()

    init() { super.init(style: .grouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Capacités"
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        "\(Capabilities.osVersionString) · \(Capabilities.deviceModel)"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        items.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        let item = items[indexPath.row]
        cell.textLabel?.text = item.title
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        cell.selectionStyle = .none

        let detail: String
        let color: UIColor
        switch item.state {
        case .active:
            detail = "Actif"; color = .systemGreen
        case .fallback(let how):
            detail = "Actif (\(how))"; color = .systemOrange
        case .unavailable(let why):
            detail = "Indisponible : \(why)"; color = .systemGray
        case .planned:
            detail = "Prévu"; color = .systemBlue
        }
        cell.detailTextLabel?.text = "\(detail) · iOS \(item.minimumOS)+"
        cell.detailTextLabel?.textColor = color
        return cell
    }
}
