//
// LocationChannelsViewController.swift
// RetroBitchat
//
// Canaux par zone (en ligne, Nostr) : choix du niveau, salon, messages privés.
//

import UIKit
import BitchatCore

final class LocationChannelsViewController: UITableViewController {

    init() { super.init(style: .grouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Canaux par zone"
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .nostrChanged, object: nil)
        NostrService.shared.requestLocation()
    }

    @objc private func reload() { tableView.reloadData() }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? GeohashLevel.allCases.count : max(1, NostrService.shared.dms.count)
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? NostrService.shared.locationStatus : "Messages privés (en ligne)"
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0
            ? "Nécessite Internet. Votre position n'est jamais envoyée : seulement le code de la zone choisie. Une identité différente est utilisée pour chaque zone."
            : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        let nostr = NostrService.shared
        if indexPath.section == 0 {
            let level = GeohashLevel.allCases[indexPath.row]
            cell.textLabel?.text = level.title
            if let gh = nostr.geohash(for: level) {
                cell.detailTextLabel?.text = "#" + gh
                cell.accessoryType = .disclosureIndicator
            } else {
                cell.detailTextLabel?.text = "…"
                cell.selectionStyle = .none
            }
        } else {
            let peers = Array(nostr.dms.keys).sorted()
            guard !peers.isEmpty else {
                cell.textLabel?.text = "Aucun"
                cell.textLabel?.textColor = .gray
                cell.selectionStyle = .none
                return cell
            }
            cell.textLabel?.text = nostr.displayName(peers[indexPath.row])
            cell.detailTextLabel?.text = nostr.dms[peers[indexPath.row]]?.last?.text
            cell.accessoryType = .disclosureIndicator
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let nostr = NostrService.shared
        if indexPath.section == 0 {
            guard let gh = nostr.geohash(for: GeohashLevel.allCases[indexPath.row]) else { return }
            nostr.join(gh)
            navigationController?.pushViewController(GeohashChatViewController(geohash: gh), animated: true)
        } else {
            let peers = Array(nostr.dms.keys).sorted()
            guard !peers.isEmpty else { return }
            navigationController?.pushViewController(GeohashDMViewController(peerPubkey: peers[indexPath.row]), animated: true)
        }
    }
}

// MARK: - Salon d'une zone

final class GeohashChatViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {

    private let geohash: String
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let inputBar = ChatInputBar()
    private let statusLabel = UILabel()
    private let timeFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    init(geohash: String) {
        self.geohash = geohash
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { inputBar }

    private var items: [GeohashMessage] { NostrService.shared.messages[geohash] ?? [] }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "#" + geohash
        view.backgroundColor = .white
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textAlignment = .center
        statusLabel.textColor = .darkGray
        statusLabel.backgroundColor = UIColor(white: 0.95, alpha: 1)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.separatorStyle = .none
        tableView.keyboardDismissMode = .interactive
        tableView.estimatedRowHeight = 44
        tableView.rowHeight = UITableView.automaticDimension
        tableView.register(MessageCell.self, forCellReuseIdentifier: MessageCell.reuseID)
        view.addSubview(statusLabel)
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusLabel.heightAnchor.constraint(equalToConstant: 24),
            tableView.topAnchor.constraint(equalTo: statusLabel.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        inputBar.field.placeholder = "Message à la zone #\(geohash) (en ligne)"
        inputBar.onSend = { NostrService.shared.send($0) }
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .nostrChanged, object: nil)
        changed()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    @objc private func changed() {
        let n = NostrService.shared.connectedRelays
        statusLabel.text = n == 0 ? "Connexion aux relais…" : "\(n) relais connecté(s) · touchez un message pour écrire en privé"
        tableView.reloadData()
        if !items.isEmpty {
            tableView.scrollToRow(at: IndexPath(row: items.count - 1, section: 0), at: .bottom, animated: true)
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MessageCell.reuseID, for: indexPath) as! MessageCell
        let m = items[indexPath.row]
        cell.configure(sender: m.displayName, text: m.content, time: timeFormatter.string(from: m.date),
                       isOwn: m.isOwn, suffix: nil)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let m = items[indexPath.row]
        guard !m.isOwn else { return }
        navigationController?.pushViewController(GeohashDMViewController(peerPubkey: m.pubkey), animated: true)
    }
}

// MARK: - Message privé dans une zone

final class GeohashDMViewController: UIViewController, UITableViewDataSource {

    private let peerPubkey: String
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let inputBar = ChatInputBar()
    private let timeFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    init(peerPubkey: String) {
        self.peerPubkey = peerPubkey
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { inputBar }

    private var items: [GeohashDM] { NostrService.shared.dms[peerPubkey] ?? [] }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "🔒 " + NostrService.shared.displayName(peerPubkey)
        view.backgroundColor = .white
        tableView.frame = view.bounds
        tableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tableView.dataSource = self
        tableView.separatorStyle = .none
        tableView.keyboardDismissMode = .interactive
        tableView.estimatedRowHeight = 44
        tableView.rowHeight = UITableView.automaticDimension
        tableView.register(MessageCell.self, forCellReuseIdentifier: MessageCell.reuseID)
        view.addSubview(tableView)
        inputBar.field.placeholder = "Message privé (chiffré, en ligne)"
        let peer = peerPubkey
        inputBar.onSend = { NostrService.shared.sendDM($0, to: peer) }
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .nostrChanged, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    @objc private func changed() {
        tableView.reloadData()
        if !items.isEmpty {
            tableView.scrollToRow(at: IndexPath(row: items.count - 1, section: 0), at: .bottom, animated: true)
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MessageCell.reuseID, for: indexPath) as! MessageCell
        let m = items[indexPath.row]
        cell.configure(sender: m.isOwn ? MeshService.shared.nickname : m.peerName, text: m.text,
                       time: timeFormatter.string(from: m.date), isOwn: m.isOwn, suffix: nil)
        return cell
    }
}
