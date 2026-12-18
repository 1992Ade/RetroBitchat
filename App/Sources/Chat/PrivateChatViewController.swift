//
// PrivateChatViewController.swift
// RetroBitchat
//
// Conversation privée chiffrée (Noise) avec un pair du mesh.
//

import UIKit
import BitchatCore

final class PrivateChatViewController: UIViewController {

    private let peerID: PeerID
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let inputBar = ChatInputBar()
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    init(peerID: PeerID) {
        self.peerID = peerID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { inputBar }

    private var messages: [MeshPrivateMessage] {
        MeshService.shared.conversations[peerID.id] ?? []
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "🔒 " + MeshService.shared.nickname(for: peerID)
        view.backgroundColor = .white

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.separatorStyle = .none
        tableView.keyboardDismissMode = .interactive
        tableView.estimatedRowHeight = 44
        tableView.rowHeight = UITableView.automaticDimension
        tableView.register(MessageCell.self, forCellReuseIdentifier: MessageCell.reuseID)
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        inputBar.field.placeholder = "Message privé (chiffré)"
        let peer = peerID
        inputBar.onSend = { text in
            guard text.utf8.count <= MeshEngine.maxPrivateMessageBytes else {
                self.showTooLong()
                return
            }
            MeshService.shared.sendPrivateMessage(text, to: peer)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(changed),
                                               name: .meshPrivateChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        MeshService.shared.markConversationRead(peerID)
        scrollToBottom(animated: false)
    }

    @objc private func changed() {
        tableView.reloadData()
        scrollToBottom(animated: true)
        if viewIfLoaded?.window != nil { MeshService.shared.markConversationRead(peerID) }
    }

    @objc private func keyboardChanged(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let overlap = max(0, view.bounds.maxY - view.convert(frame, from: nil).minY)
        tableView.contentInset.bottom = overlap
        tableView.scrollIndicatorInsets.bottom = overlap
        scrollToBottom(animated: false)
    }

    private func scrollToBottom(animated: Bool) {
        guard !messages.isEmpty else { return }
        tableView.scrollToRow(at: IndexPath(row: messages.count - 1, section: 0), at: .bottom, animated: animated)
    }

    private func showTooLong() {
        let alert = UIAlertController(title: "Message trop long",
                                      message: "Un message privé fait au plus \(MeshEngine.maxPrivateMessageBytes) octets sur le mesh.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    static func label(for state: MeshDeliveryState) -> String {
        switch state {
        case .sending: return "⏳ connexion…"
        case .sent: return "✓ envoyé"
        case .carried: return "📦 confié au courrier"
        case .delivered: return "✓✓ reçu"
        case .read: return "✓✓ lu"
        case .failed: return "⚠︎ échec"
        }
    }
}

extension PrivateChatViewController: UITableViewDataSource {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        messages.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MessageCell.reuseID, for: indexPath) as! MessageCell
        let m = messages[indexPath.row]
        cell.configure(sender: m.isOwn ? MeshService.shared.nickname : m.peerNickname,
                       text: m.text, time: timeFormatter.string(from: m.timestamp),
                       isOwn: m.isOwn, suffix: m.isOwn ? Self.label(for: m.state) : nil)
        return cell
    }
}
