//
// MediaSupport.swift
// RetroBitchat
//
// Photos et messages vocaux : préparation (compression adaptée au débit du
// BLE), stockage local, affichage et lecture. UIKit / AVFoundation iOS 12.
//

import AVFoundation
import UIKit
import BitchatCore

private func mediaLog(_ s: String) { MeshDiagnostics.shared.log("📎 " + s) }

enum MediaLimits {
    /// Le BLE d'un vieil iPhone avance à quelques Ko/s : on vise petit.
    // Comme bitchat : 448 px, JPEG 0,82.
    static let photoMaxDimension: CGFloat = 448
    static let photoJPEGQuality: CGFloat = 0.82
    static let voiceMaxSeconds: TimeInterval = 60
}

enum MediaStore {
    static var directory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Écrit le fichier reçu ou envoyé et renvoie son URL locale.
    static func save(_ file: MeshFile) -> URL {
        let ext = (file.fileName as NSString).pathExtension
        let safeID = file.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let url = directory.appendingPathComponent(safeID + (ext.isEmpty ? "" : "." + ext))
        if !FileManager.default.fileExists(atPath: url.path) {
            try? file.content.write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        }
        return url
    }

    static func delete(_ file: MeshFile) {
        let ext = (file.fileName as NSString).pathExtension
        let safeID = file.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(safeID + (ext.isEmpty ? "" : "." + ext)))
    }

    static func compressPhoto(_ image: UIImage) -> Data? {
        let size = image.size
        let scale = min(1, MediaLimits.photoMaxDimension / max(size.width, size.height))
        let target = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        UIGraphicsBeginImageContextWithOptions(target, true, 1)
        image.draw(in: CGRect(origin: .zero, size: target))
        let resized = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return resized?.jpegData(compressionQuality: MediaLimits.photoJPEGQuality)
    }

    static func describe(_ file: MeshFile) -> String {
        let kb = max(1, file.content.count / 1024)
        if file.isImage { return "📷 Photo (\(kb) Ko) — toucher pour voir" }
        if file.isAudio { return "🎤 Message vocal (\(kb) Ko) — toucher pour écouter" }
        return "📎 \(file.fileName) (\(kb) Ko)"
    }
}

/// Lecture d'un vocal ou affichage d'une photo depuis n'importe quel écran.
enum MediaPresenter {
    private static var player: AVAudioPlayer?

    static func open(_ file: MeshFile, from controller: UIViewController) {
        let url = MediaStore.save(file)
        if file.isImage, let image = UIImage(contentsOfFile: url.path) {
            controller.present(UINavigationController(rootViewController: ImageViewerController(image: image)),
                               animated: true)
        } else if file.isAudio {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try? AVAudioSession.sharedInstance().setActive(true)
            player = try? AVAudioPlayer(contentsOf: url)
            player?.play()
        } else {
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            controller.present(share, animated: true)
        }
    }
}

final class ImageViewerController: UIViewController, UIScrollViewDelegate {
    private let image: UIImage
    private let imageView = UIImageView()

    init(image: UIImage) {
        self.image = image
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(share))
        let scroll = UIScrollView(frame: view.bounds)
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.delegate = self
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.frame = scroll.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(imageView)
        view.addSubview(scroll)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    @objc private func close() { dismiss(animated: true) }
    @objc private func share() {
        present(UIActivityViewController(activityItems: [image], applicationActivities: nil), animated: true)
    }
}

/// Enregistreur de message vocal (AAC mono, débit faible pour le BLE).
final class VoiceRecorderController: UIViewController {
    var onFinish: ((Data) -> Void)?

    private var recorder: AVAudioRecorder?
    private let label = UILabel()
    private let button = UIButton(type: .system)
    private var timer: Timer?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("vocal.m4a")

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        title = "Message vocal"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        label.font = UIFont(name: "Menlo", size: 40) ?? .systemFont(ofSize: 40)
        label.textAlignment = .center
        label.text = "0:00"
        button.titleLabel?.font = .boldSystemFont(ofSize: 22)
        button.setTitle("● Enregistrer", for: .normal)
        button.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.spacing = 30
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    @objc private func toggle() {
        if let recorder = recorder, recorder.isRecording { stopAndSend(); return }
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async { granted ? self.start() : self.denied() }
        }
    }

    private func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? session.setActive(true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            // Comme l'officiel (16 kbit/s) : un tiers de trames en moins. Tout
            // fichier doit avoir traversé en 2 min, sinon l'officiel le refuse
            // (écart d'horodatage maximal 120 s, vérifié sur chaque fragment).
            AVEncoderBitRateKey: 16_000,
        ]
        guard let rec = try? AVAudioRecorder(url: url, settings: settings), rec.record(forDuration: MediaLimits.voiceMaxSeconds) else {
            mediaLog("✗ l'enregistreur n'a pas démarré")
            denied(); return
        }
        recorder = rec
        button.setTitle("■ Arrêter et envoyer", for: .normal)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, let rec = self.recorder else { return }
            let t = Int(rec.currentTime)
            self.label.text = String(format: "%d:%02d", t / 60, t % 60)
            if !rec.isRecording { self.stopAndSend() }
        }
    }

    private func stopAndSend() {
        timer?.invalidate()
        recorder?.stop()
        recorder = nil
        if let data = try? Data(contentsOf: url), data.count > 0 {
            mediaLog("vocal prêt (\(data.count) o), envoi")
            onFinish?(data)
        } else {
            mediaLog("✗ enregistrement vide ou illisible")
        }
        dismiss(animated: true)
    }

    private func denied() {
        label.text = "Micro refusé"
        label.font = .systemFont(ofSize: 20)
    }

    @objc private func cancel() {
        timer?.invalidate()
        recorder?.stop()
        recorder?.deleteRecording()
        dismiss(animated: true)
    }
}

/// Feuille « joindre » commune aux écrans de discussion.
final class AttachmentFlow: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private weak var host: UIViewController?
    private let send: (Data, String, String) -> Void   // données, nom, MIME
    private var retainSelf: AttachmentFlow?

    init(host: UIViewController, send: @escaping (Data, String, String) -> Void) {
        self.host = host
        self.send = send
    }

    func present(from sourceView: UIView) {
        guard let host = host else { return }
        let sheet = UIAlertController(title: nil, message: "Les fichiers passent lentement sur le Bluetooth.",
                                      preferredStyle: .actionSheet)
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            sheet.addAction(UIAlertAction(title: "Prendre une photo", style: .default) { _ in
                mediaLog("choix : appareil photo"); self.afterSheet { self.pick(.camera) } })
        }
        sheet.addAction(UIAlertAction(title: "Choisir une photo", style: .default) { _ in
            mediaLog("choix : galerie"); self.afterSheet { self.pick(.photoLibrary) } })
        sheet.addAction(UIAlertAction(title: "Message vocal", style: .default) { _ in
            mediaLog("choix : vocal"); self.afterSheet { self.recordVoice() } })
        sheet.addAction(UIAlertAction(title: "Annuler", style: .cancel) { _ in
            mediaLog("menu joindre annulé"); self.retainSelf = nil })
        sheet.popoverPresentationController?.sourceView = sourceView
        sheet.popoverPresentationController?.sourceRect = sourceView.bounds
        retainSelf = self
        mediaLog("menu joindre ouvert")
        host.present(sheet, animated: true)
    }

    /// Attend que le menu soit vraiment fermé avant d'afficher autre chose :
    /// sinon iOS peut refuser la présentation sans rien dire.
    private func afterSheet(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: action)
    }

    /// Contrôleur le plus haut affiché, pour présenter par-dessus.
    private var presenter: UIViewController? {
        var top = host
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    private func pick(_ source: UIImagePickerController.SourceType) {
        guard UIImagePickerController.isSourceTypeAvailable(source) else {
            mediaLog("source photo indisponible"); return
        }
        let picker = UIImagePickerController()
        picker.sourceType = source
        picker.delegate = self
        show(picker, label: source == .camera ? "appareil photo" : "galerie")
    }

    private func recordVoice() {
        let recorder = VoiceRecorderController()
        recorder.onFinish = { [send] data in send(data, "voice_\(UUID().uuidString).m4a", "audio/mp4") }
        show(UINavigationController(rootViewController: recorder), label: "enregistreur")
        retainSelf = nil
    }

    /// Présente l'écran et le note au journal. Si le menu est encore en train
    /// de se fermer, iOS refuserait sans rien dire : on réessaie un peu plus tard.
    private func show(_ controller: UIViewController, label: String, attempt: Int = 0) {
        guard let presenter = presenter else {
            mediaLog("✗ \(label) : aucun écran pour l'afficher"); retainSelf = nil; return
        }
        if presenter.isBeingPresented || presenter.isBeingDismissed
            || presenter.presentedViewController?.isBeingDismissed == true {
            guard attempt < 10 else { mediaLog("✗ \(label) : écran occupé, abandon"); retainSelf = nil; return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.show(controller, label: label, attempt: attempt + 1) }
            return
        }
        mediaLog("\(label) : ouverture")
        presenter.present(controller, animated: true) {
            mediaLog(controller.presentingViewController == nil ? "✗ \(label) refusé par iOS" : "\(label) affiché")
        }
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
        if let image = image, let data = MediaStore.compressPhoto(image) {
            mediaLog("photo prête (\(data.count) o), envoi")
            send(data, "img_\(UUID().uuidString).jpg", "image/jpeg")
        } else {
            mediaLog(image == nil ? "✗ aucune image renvoyée par la galerie" : "✗ compression de la photo impossible")
        }
        retainSelf = nil
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
        retainSelf = nil
    }
}
