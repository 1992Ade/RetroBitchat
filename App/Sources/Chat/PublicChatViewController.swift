//
// PublicChatViewController.swift
// RetroBitchat
//
// Salon public du mesh : messages des appareils proches (et relayés).
// UIKit pur, compatible iOS 12.
//

import UIKit
import BitchatCore

/// Élément d'un fil de discussion : texte ou fichier.
enum ChatRow {
    case publicText(MeshPublicMessage)
    case privateText(MeshPrivateMessage)
    case file(MeshFile)

    var date: Date {
        switch self {
        case .publicText(let m): return m.timestamp
        case .privateText(let m): return m.timestamp
        case .file(let f): return f.timestamp
        }
    }
}

final class PublicChatViewController: UIViewController {

    private let tableView = UITableView(frame: .zero, style: .plain)
    private let statusLabel = UILabel()
    private let inputBar = ChatInputBar()
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { inputBar }

    private var rows: [ChatRow] = []

    private func rebuildRows() {
        let mesh = MeshService.shared
        rows = (mesh.messages.map { ChatRow.publicText($0) } + mesh.publicFiles.map { ChatRow.file($0) })
            .sorted { $0.date < $1.date }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "#mesh"
        view.backgroundColor = .white

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Réglages", style: .plain, target: self, action: #selector(openSettings))
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(title: "Pairs", style: .plain, target: self, action: #selector(openPeers)),
            UIBarButtonItem(title: "Zones", style: .plain, target: self, action: #selector(openZones)),
        ]

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textAlignment = .center
        statusLabel.textColor = .darkGray
        statusLabel.backgroundColor = UIColor(white: 0.95, alpha: 1)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.separatorStyle = .none
        tableView.keyboardDismissMode = .interactive
        tableView.estimatedRowHeight = 44
        tableView.rowHeight = UITableView.automaticDimension
        tableView.register(MessageCell.self, forCellReuseIdentifier: MessageCell.reuseID)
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

        inputBar.onSend = { text in MeshService.shared.sendPublicMessage(text) }
        inputBar.onAttach = { [weak self] source in
            guard let self = self else { return }
            AttachmentFlow(host: self) { data, name, mime in
                MeshService.shared.sendFile(data, fileName: name, mimeType: mime, to: nil)
            }.present(from: source)
        }

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(messagesChanged), name: .meshMessagesChanged, object: nil)
        nc.addObserver(self, selector: #selector(stateChanged), name: .meshStateChanged, object: nil)
        nc.addObserver(self, selector: #selector(stateChanged), name: .meshPrivateChanged, object: nil)
        nc.addObserver(self, selector: #selector(appBecameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardChanged(_:)),
                       name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        stateChanged()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        MeshService.shared.isViewingPublicChat = true
        MeshService.shared.markPublicRead()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        MeshService.shared.isViewingPublicChat = false
    }

    @objc private func appBecameActive() {
        if MeshService.shared.isViewingPublicChat { MeshService.shared.markPublicRead() }
    }

    @objc private func messagesChanged() {
        rebuildRows()
        tableView.reloadData()
        scrollToBottom(animated: true)
    }

    @objc private func stateChanged() {
        let mesh = MeshService.shared
        switch mesh.radioState {
        case .poweredOff: statusLabel.text = "Bluetooth désactivé"
        case .unauthorized: statusLabel.text = "Bluetooth non autorisé (Réglages › Confidentialité)"
        case .unsupported: statusLabel.text = "Bluetooth LE non pris en charge"
        case .unknown: statusLabel.text = "Démarrage du Bluetooth…"
        case .on:
            let peers = mesh.peers.count
            statusLabel.text = "\(mesh.nickname) · \(mesh.linkCount) lien(s) · \(peers) pair(s) sur le mesh"
        }
        let privateUnread = mesh.unreadCounts.values.reduce(0, +)
        navigationItem.rightBarButtonItems?.first?.title = privateUnread > 0
            ? "Pairs ● \(privateUnread)" : "Pairs (\(mesh.peers.count))"
    }

    @objc private func keyboardChanged(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let overlap = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        tableView.contentInset.bottom = overlap
        tableView.scrollIndicatorInsets.bottom = overlap
        scrollToBottom(animated: false)
    }

    private func scrollToBottom(animated: Bool) {
        let count = rows.count
        guard count > 0 else { return }
        tableView.scrollToRow(at: IndexPath(row: count - 1, section: 0), at: .bottom, animated: animated)
    }

    @objc private func openPeers() {
        navigationController?.pushViewController(PeersViewController(), animated: true)
    }

    @objc private func openZones() {
        navigationController?.pushViewController(LocationChannelsViewController(), animated: true)
    }

    @objc private func openSettings() {
        navigationController?.pushViewController(SettingsViewController(), animated: true)
    }
}

extension PublicChatViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MessageCell.reuseID, for: indexPath) as! MessageCell
        switch rows[indexPath.row] {
        case .publicText(let message):
            cell.configure(with: message, time: timeFormatter.string(from: message.timestamp))
        case .file(let f):
            cell.configure(sender: f.senderNickname, text: MediaStore.describe(f),
                           time: timeFormatter.string(from: f.timestamp), isOwn: f.isOwn, suffix: nil)
        case .privateText: break
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if case .file(let f) = rows[indexPath.row] { MediaPresenter.open(f, from: self) }
    }
}

// MARK: - Cellule

final class MessageCell: UITableViewCell {
    static let reuseID = "message"
    private let body = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        body.numberOfLines = 0
        body.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            body.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            body.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    func configure(with message: MeshPublicMessage, time: String) {
        configure(sender: message.senderNickname, text: message.text, time: time,
                  isOwn: message.isOwn, suffix: nil)
    }

    func configure(sender: String, text body: String, time: String, isOwn: Bool, suffix: String?) {
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: "[\(time)] ", attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.gray]))
        let nameColor = isOwn ? UIColor(red: 0.0, green: 0.55, blue: 0.3, alpha: 1) : UIColor.systemBlue
        text.append(NSAttributedString(string: "<\(sender)> ", attributes: [
            .font: UIFont.boldSystemFont(ofSize: 15), .foregroundColor: nameColor]))
        text.append(NSAttributedString(string: body, attributes: [
            .font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor.black]))
        if let suffix = suffix {
            text.append(NSAttributedString(string: "  " + suffix, attributes: [
                .font: UIFont.systemFont(ofSize: 11), .foregroundColor: UIColor.gray]))
        }
        self.body.attributedText = text
    }
}

// MARK: - Barre de saisie

final class ChatInputBar: UIView, UITextFieldDelegate {
    var onSend: ((String) -> Void)?
    var onAttach: ((UIView) -> Void)? {
        didSet { attachButton.isHidden = onAttach == nil }
    }
    let field = UITextField()
    private let attachButton = UIButton(type: .system)
    private let button = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 50))
        autoresizingMask = .flexibleHeight
        backgroundColor = UIColor(white: 0.97, alpha: 1)

        field.placeholder = "Message à tout le monde à proximité"
        field.borderStyle = .roundedRect
        field.returnKeyType = .send
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false

        button.setTitle("Envoyer", for: .normal)
        button.titleLabel?.font = .boldSystemFont(ofSize: 15)
        button.addTarget(self, action: #selector(send), for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)

        attachButton.setTitle("＋", for: .normal)
        attachButton.titleLabel?.font = .boldSystemFont(ofSize: 24)
        attachButton.isHidden = true
        attachButton.translatesAutoresizingMaskIntoConstraints = false
        attachButton.setContentHuggingPriority(.required, for: .horizontal)
        attachButton.addTarget(self, action: #selector(attach), for: .touchUpInside)

        addSubview(attachButton)
        addSubview(field)
        addSubview(button)
        NSLayoutConstraint.activate([
            attachButton.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            attachButton.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            attachButton.widthAnchor.constraint(equalToConstant: 32),
            field.leadingAnchor.constraint(equalTo: attachButton.trailingAnchor, constant: 4),
            field.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            field.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8),
            button.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 8),
            button.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            button.centerYAnchor.constraint(equalTo: field.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 50) }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        send()
        return false
    }

    @objc private func attach() {
        onAttach?(attachButton)
    }

    @objc private func send() {
        guard let text = field.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        onSend?(text)
        field.text = nil
    }
}
