//
// ChatCells.swift
// RetroBitchat
//
// Bulles de discussion : texte, aperçu des photos, lecteur des vocaux.
// UIKit iOS 12 (pas de SF Symbols : icônes dessinées à la main).
//

import AVFoundation
import ImageIO
import UIKit
import BitchatCore

enum ChatStyle {
    static let background = UIColor(white: 0.94, alpha: 1)
    static let ownBubble = UIColor(red: 0.13, green: 0.58, blue: 0.36, alpha: 1)
    static let otherBubble = UIColor.white
    static let photoSide: CGFloat = 210

    /// Couleur stable par pseudo, comme les clients IRC (et bitchat).
    static func color(for name: String) -> UIColor {
        var hash: UInt32 = 5381
        for byte in name.utf8 { hash = (hash &* 33) &+ UInt32(byte) }
        return UIColor(hue: CGFloat(hash % 360) / 360, saturation: 0.65, brightness: 0.6, alpha: 1)
    }
}

// MARK: - Cellule

final class MessageCell: UITableViewCell {
    static let reuseID = "message"

    private let bubble = UIView()
    private let stack = UIStackView()
    private let nameLabel = UILabel()
    private let bodyLabel = UILabel()
    private let photoView = UIImageView()
    private let voiceView = VoiceNoteView()
    private let footerLabel = UILabel()
    private var photoWidth: NSLayoutConstraint!
    private var photoHeight: NSLayoutConstraint!
    private var ownConstraints: [NSLayoutConstraint] = []
    private var otherConstraints: [NSLayoutConstraint] = []
    private var shownFileID: String?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        bubble.layer.cornerRadius = 16
        bubble.layer.shadowColor = UIColor.black.cgColor
        bubble.layer.shadowOpacity = 0.06
        bubble.layer.shadowRadius = 1.5
        bubble.layer.shadowOffset = CGSize(width: 0, height: 1)
        bubble.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bubble)

        stack.axis = .vertical
        stack.spacing = 4
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 7, left: 12, bottom: 6, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(stack)

        nameLabel.font = .boldSystemFont(ofSize: 13)
        bodyLabel.font = .systemFont(ofSize: 16)
        bodyLabel.numberOfLines = 0
        footerLabel.font = .systemFont(ofSize: 11)
        footerLabel.textAlignment = .right

        photoView.contentMode = .scaleAspectFill
        photoView.clipsToBounds = true
        photoView.layer.cornerRadius = 10
        photoView.backgroundColor = UIColor(white: 0.85, alpha: 1)
        photoWidth = photoView.widthAnchor.constraint(equalToConstant: ChatStyle.photoSide)
        photoHeight = photoView.heightAnchor.constraint(equalToConstant: ChatStyle.photoSide)
        photoWidth.priority = UILayoutPriority(999)
        photoHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([photoWidth, photoHeight])

        [nameLabel, bodyLabel, photoView, voiceView, footerLabel].forEach { stack.addArrangedSubview($0) }

        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 3),
            bubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -3),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.8),
            stack.topAnchor.constraint(equalTo: bubble.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bubble.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: bubble.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bubble.trailingAnchor),
        ])
        ownConstraints = [
            bubble.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: margins.leadingAnchor, constant: 40),
        ]
        otherConstraints = [
            bubble.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            bubble.trailingAnchor.constraint(lessThanOrEqualTo: margins.trailingAnchor, constant: -40),
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownFileID = nil
        photoView.image = nil
        voiceView.file = nil
    }

    // MARK: Texte

    func configure(with message: MeshPublicMessage, time: String) {
        configure(sender: message.senderNickname, text: message.text, time: time,
                  isOwn: message.isOwn, suffix: nil)
    }

    func configure(sender: String, text: String, time: String, isOwn: Bool, suffix: String?,
                   showSender: Bool = true) {
        layout(sender: sender, time: time, isOwn: isOwn, suffix: suffix, showSender: showSender)
        bodyLabel.isHidden = false
        bodyLabel.text = text
        photoView.isHidden = true
        voiceView.isHidden = true
        voiceView.file = nil
        shownFileID = nil
    }

    // MARK: Fichier

    func configure(file: MeshFile, sender: String, time: String, suffix: String?, showSender: Bool = true) {
        layout(sender: sender, time: time, isOwn: file.isOwn, suffix: suffix, showSender: showSender)
        if file.isImage {
            bodyLabel.isHidden = true
            voiceView.isHidden = true
            voiceView.file = nil
            photoView.isHidden = false
            let size = ThumbnailCache.shared.pixelSize(of: file) ?? CGSize(width: 1, height: 1)
            let ratio = size.width > 0 ? size.height / size.width : 1
            let side = ChatStyle.photoSide
            // Pas plus de 210 pt sur le grand côté, pas moins de 90 sur le petit.
            photoWidth.constant = ratio > 1 ? max(90, side / ratio) : side
            photoHeight.constant = ratio > 1 ? side : max(90, side * ratio)
            guard shownFileID != file.id else { return }
            shownFileID = file.id
            photoView.image = nil
            ThumbnailCache.shared.thumbnail(for: file, maxPixel: side * UIScreen.main.scale) { [weak self] image in
                guard let self = self, self.shownFileID == file.id else { return }
                self.photoView.image = image
            }
        } else if file.isAudio {
            bodyLabel.isHidden = true
            photoView.isHidden = true
            voiceView.isHidden = false
            voiceView.tint = file.isOwn ? .white : ChatStyle.ownBubble
            voiceView.file = file
            shownFileID = file.id
        } else {
            photoView.isHidden = true
            voiceView.isHidden = true
            voiceView.file = nil
            bodyLabel.isHidden = false
            bodyLabel.text = "📎 \(file.fileName) (\(max(1, file.content.count / 1024)) Ko)"
            shownFileID = file.id
        }
    }

    private func layout(sender: String, time: String, isOwn: Bool, suffix: String?, showSender: Bool) {
        NSLayoutConstraint.deactivate(isOwn ? otherConstraints : ownConstraints)
        NSLayoutConstraint.activate(isOwn ? ownConstraints : otherConstraints)
        bubble.backgroundColor = isOwn ? ChatStyle.ownBubble : ChatStyle.otherBubble
        nameLabel.isHidden = isOwn || !showSender
        nameLabel.text = sender
        nameLabel.textColor = ChatStyle.color(for: sender)
        bodyLabel.textColor = isOwn ? .white : .black
        footerLabel.textColor = isOwn ? UIColor(white: 1, alpha: 0.75) : .gray
        footerLabel.text = suffix.map { "\(time)  \($0)" } ?? time
    }
}

// MARK: - Aperçus de photos

/// Vignettes réduites une fois (ImageIO), gardées en mémoire tant qu'iOS le permet.
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()
    private var sizes: [String: CGSize] = [:]
    private let queue = DispatchQueue(label: "retrobitchat.thumbnails", qos: .userInitiated)

    init() { cache.countLimit = 60 }

    func pixelSize(of file: MeshFile) -> CGSize? {
        if let size = sizes[file.id] { return size }
        guard let source = CGImageSourceCreateWithData(file.content as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = props[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let size = orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        sizes[file.id] = size
        return size
    }

    func thumbnail(for file: MeshFile, maxPixel: CGFloat, completion: @escaping (UIImage?) -> Void) {
        let key = file.id as NSString
        if let image = cache.object(forKey: key) { completion(image); return }
        let data = file.content
        queue.async { [cache] in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            var image: UIImage?
            if let source = CGImageSourceCreateWithData(data as CFData, nil),
               let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                image = UIImage(cgImage: cg)
            }
            if let image = image { cache.setObject(image, forKey: key) }
            DispatchQueue.main.async { completion(image) }
        }
    }
}

// MARK: - Lecture des vocaux

/// Un seul vocal à la fois, quel que soit l'écran.
final class VoicePlayback: NSObject, AVAudioPlayerDelegate {
    static let shared = VoicePlayback()
    static let changed = Notification.Name("RetroVoicePlaybackChanged")

    private(set) var currentID: String?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var durations: [String: TimeInterval] = [:]

    func duration(of file: MeshFile) -> TimeInterval {
        if file.id == currentID, let player = player { return player.duration }
        if let d = durations[file.id] { return d }
        let d = (try? AVAudioPlayer(data: file.content))?.duration ?? 0
        durations[file.id] = d
        return d
    }

    func isPlaying(_ file: MeshFile) -> Bool { currentID == file.id && player?.isPlaying == true }

    func position(of file: MeshFile) -> TimeInterval {
        currentID == file.id ? (player?.currentTime ?? 0) : 0
    }

    func toggle(_ file: MeshFile) {
        if currentID == file.id, let player = player {
            if player.isPlaying { player.pause(); stopTimer() } else { activateSession(); player.play(); startTimer() }
            post()
            return
        }
        stop()
        let url = MediaStore.save(file)
        guard let player = try? AVAudioPlayer(contentsOf: url) else {
            MeshDiagnostics.shared.log("📎 ✗ vocal illisible (\(file.mimeType), \(file.content.count) o)")
            return
        }
        activateSession()
        player.delegate = self
        player.prepareToPlay()
        player.play()
        self.player = player
        currentID = file.id
        durations[file.id] = player.duration
        startTimer()
        post()
    }

    func seek(_ file: MeshFile, to fraction: Double) {
        guard currentID == file.id, let player = player else { return }
        player.currentTime = max(0, min(1, fraction)) * player.duration
        post()
    }

    func stop() {
        player?.stop()
        player = nil
        currentID = nil
        stopTimer()
        post()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        player.currentTime = 0
        stopTimer()
        currentID = nil
        self.player = nil
        post()
    }

    private func activateSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.post() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func post() { NotificationCenter.default.post(name: Self.changed, object: self) }
}

/// Bouton lecture / pause, slider de position et durée.
final class VoiceNoteView: UIView {
    var file: MeshFile? { didSet { refresh() } }
    var tint: UIColor = ChatStyle.ownBubble { didSet { applyTint() } }

    private let button = PlayPauseButton()
    private let slider = UISlider()
    private let timeLabel = UILabel()
    private var isScrubbing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        button.translatesAutoresizingMaskIntoConstraints = false
        slider.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        slider.setThumbImage(Self.thumb(diameter: 12), for: .normal)
        slider.addTarget(self, action: #selector(scrubBegan), for: .touchDown)
        slider.addTarget(self, action: #selector(scrubEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        button.addTarget(self, action: #selector(tapped), for: .touchUpInside)
        addSubview(button)
        addSubview(slider)
        addSubview(timeLabel)
        // Priorité 999 : la pile met une hauteur nulle quand la vue est cachée.
        let width = widthAnchor.constraint(equalToConstant: 220)
        let height = heightAnchor.constraint(equalToConstant: 40)
        width.priority = UILayoutPriority(999)
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            width, height,
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 36),
            button.heightAnchor.constraint(equalToConstant: 36),
            slider.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 8),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
            timeLabel.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 8),
            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            timeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: VoicePlayback.changed, object: nil)
        applyTint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    private func applyTint() {
        button.color = tint
        slider.minimumTrackTintColor = tint
        slider.maximumTrackTintColor = tint.withAlphaComponent(0.3)
        slider.setThumbImage(Self.thumb(diameter: 12, color: tint), for: .normal)
        timeLabel.textColor = tint
    }

    @objc private func refresh() {
        guard let file = file else { return }
        let playback = VoicePlayback.shared
        let duration = playback.duration(of: file)
        let position = playback.position(of: file)
        button.isPlaying = playback.isPlaying(file)
        if !isScrubbing { slider.value = duration > 0 ? Float(position / duration) : 0 }
        let shown = playback.currentID == file.id ? position : duration
        let seconds = Int(shown.rounded())
        timeLabel.text = String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    @objc private func tapped() {
        guard let file = file else { return }
        VoicePlayback.shared.toggle(file)
    }

    @objc private func scrubBegan() { isScrubbing = true }

    @objc private func scrubEnded() {
        isScrubbing = false
        guard let file = file else { return }
        if VoicePlayback.shared.currentID != file.id { VoicePlayback.shared.toggle(file) }
        VoicePlayback.shared.seek(file, to: Double(slider.value))
    }

    private static func thumb(diameter: CGFloat, color: UIColor = ChatStyle.ownBubble) -> UIImage? {
        let size = CGSize(width: diameter, height: diameter)
        UIGraphicsBeginImageContextWithOptions(size, false, 0)
        color.setFill()
        UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        let image = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return image
    }
}

/// Rond avec triangle (lecture) ou deux barres (pause), dessiné : iOS 12 n'a pas SF Symbols.
final class PlayPauseButton: UIControl {
    var color: UIColor = ChatStyle.ownBubble { didSet { setNeedsDisplay() } }
    var isPlaying = false { didSet { if oldValue != isPlaying { setNeedsDisplay() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    override var isHighlighted: Bool { didSet { alpha = isHighlighted ? 0.5 : 1 } }

    override func draw(_ rect: CGRect) {
        let circle = bounds.insetBy(dx: 1, dy: 1)
        color.setFill()
        UIBezierPath(ovalIn: circle).fill()
        // Symbole évidé dans le rond.
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setBlendMode(.clear)
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let s = bounds.width * 0.22
        if isPlaying {
            let w = s * 0.55, h = s * 2
            UIBezierPath(roundedRect: CGRect(x: c.x - s * 0.75 - w / 2, y: c.y - h / 2, width: w, height: h), cornerRadius: 1).fill()
            UIBezierPath(roundedRect: CGRect(x: c.x + s * 0.75 - w / 2, y: c.y - h / 2, width: w, height: h), cornerRadius: 1).fill()
        } else {
            let p = UIBezierPath()
            p.move(to: CGPoint(x: c.x - s * 0.7, y: c.y - s))
            p.addLine(to: CGPoint(x: c.x + s * 1.1, y: c.y))
            p.addLine(to: CGPoint(x: c.x - s * 0.7, y: c.y + s))
            p.close()
            p.fill()
        }
    }
}
