//
// DiagnosticsViewController.swift
// RetroBitchat
//
// Journal du mesh : liens, paquets reçus et envoyés, rejets et raisons.
// Sert à comprendre un problème de compatibilité sur le terrain.
//

import UIKit
import BitchatCore

final class DiagnosticsViewController: UIViewController {
    private let textView = UITextView()
    private let formatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Journal"
        view.backgroundColor = .white
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(share)),
            UIBarButtonItem(barButtonSystemItem: .trash, target: self, action: #selector(clear)),
        ]
        textView.frame = view.bounds
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.isEditable = false
        textView.font = UIFont(name: "Menlo", size: 11)
        view.addSubview(textView)
        MeshDiagnostics.shared.onChange = { [weak self] in
            DispatchQueue.main.async { self?.reload() }
        }
        reload()
    }

    deinit { MeshDiagnostics.shared.onChange = nil }

    private var text: String {
        let mesh = MeshService.shared
        let header = "RetroBitchat · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · \(Capabilities.deviceModel)\n"
            + "moi : \(mesh.nickname) (\(mesh.myPeerID)) · \(mesh.linkCount) lien(s) · \(mesh.peers.count) pair(s)\n\n"
        return header + MeshDiagnostics.shared.snapshot
            .map { "\(formatter.string(from: $0.date)) \($0.text)" }
            .joined(separator: "\n")
    }

    private func reload() {
        textView.text = text
        let end = NSRange(location: max(0, textView.text.count - 1), length: 1)
        textView.scrollRangeToVisible(end)
    }

    @objc private func share() {
        let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.first
        present(sheet, animated: true)
    }

    @objc private func clear() { MeshDiagnostics.shared.clear() }
}
