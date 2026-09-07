import AppKit
import AndrOSCore

/// Arama penceresi: gelen arama, giden arama ve gorusme.
///
/// Tek pencere uc durumu birden gosteriyor. Ayri pencereler yapmak
/// durum degisiminde pencere kapanip acilmasi demekti — arama kabul
/// edilirken ekranin yanip sonmesi kotu durur.
final class CallWindowController: NSWindowController {

    static let shared = CallWindowController()

    /// Karsi tarafin goruntusu. Kare gelene kadar gizli duruyor;
    /// bos siyah bir kutu gostermek "baglanti yok" izlenimi veriyordu.
    private let videoView = NSView()
    private let videoLayer = CALayer()
    private var onScreen: CVPixelBuffer?

    private let avatar = AvatarView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let buttons = NSStackView()
    private let quickBox = NSPopUpButton()

    private var peer = ""

    convenience init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 380),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = L("Arama", "Call")
        w.isReleasedWhenClosed = false
        w.level = .floating          // arama her seyin ustunde durmali
        w.center()
        self.init(window: w)

        avatar.translatesAutoresizingMaskIntoConstraints = false
        avatar.widthAnchor.constraint(equalToConstant: 86).isActive = true
        avatar.heightAnchor.constraint(equalToConstant: 86).isActive = true

        nameLabel.font = .systemFont(ofSize: 19, weight: .semibold)
        nameLabel.alignment = .center
        stateLabel.font = .systemFont(ofSize: 12)
        stateLabel.textColor = .secondaryLabelColor
        stateLabel.alignment = .center
        noteLabel.font = .systemFont(ofSize: 12)
        noteLabel.alignment = .center
        noteLabel.textColor = .systemOrange
        noteLabel.isHidden = true
        noteLabel.preferredMaxLayoutWidth = 260

        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.alignment = .centerY

        quickBox.isHidden = true
        quickBox.target = self
        quickBox.action = #selector(quickPicked)

        videoView.wantsLayer = true
        videoView.layer?.backgroundColor = NSColor.black.cgColor
        videoView.layer?.cornerRadius = 10
        videoLayer.contentsGravity = .resizeAspect
        videoView.layer?.addSublayer(videoLayer)
        videoView.isHidden = true
        videoView.translatesAutoresizingMaskIntoConstraints = false
        videoView.widthAnchor.constraint(equalToConstant: 272).isActive = true
        videoView.heightAnchor.constraint(equalToConstant: 204).isActive = true

        // Gelen kare: `IOSurface` dogrudan katmana. VideoToolbox zaten
        // IOSurface destekli tampon uretiyor; CGImage'e cevirmek her
        // karede bosuna kopyalama olurdu.
        CallVideo.shared.onRemoteFrame = { [weak self] px in
            guard let self, let surf = CVPixelBufferGetIOSurface(px) else { return }
            DispatchQueue.main.async {
                self.videoView.isHidden = false
                self.videoLayer.frame = self.videoView.bounds
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.videoLayer.contents = surf.takeUnretainedValue()
                CATransaction.commit()
                // Ekrandaki karenin tamponu ELDE TUTULUYOR: cozucunun
                // havuzu geri alirsa goruntu yirtiliyor.
                self.onScreen = px
            }
        }

        let stack = NSStackView(views: [videoView, avatar, nameLabel, stateLabel,
                                        noteLabel, buttons, quickBox])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let host = NSView()
        host.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: host.topAnchor),
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            stack.bottomAnchor.constraint(greaterThanOrEqualTo: host.bottomAnchor,
                                          constant: -8),
        ])
        w.contentView = host
    }

    /// Durum degisince pencereyi tazeler; gerekiyorsa acar ya da kapatir.
    /// Son ad cozucusu. Denetim dugmeleri pencereyi yeniden ciziyor
    /// ve o anda cozucu elde olmazsa ekranda ham kimlik kalirdi.
    private var resolveName: (String) -> String = { $0 }

    func apply(_ state: CallEngine.State,
               name: @escaping (String) -> String) {
        resolveName = name
        switch state {
        case .idle:
            close()
            return

        case .ringing(let p, let video):
            peer = p
            show(name(p), video ? L("Görüntülü arama", "Video call")
                                : L("Arıyor…", "Calling…"))
            setButtons([
                ("phone.down.fill", L("Reddet", "Decline"), #selector(decline), NSColor.systemRed),
                ("phone.fill", L("Kabul et", "Accept"), #selector(accept), NSColor.systemGreen),
            ])
            // HIZLI CEVAP: reddederken tek dokunusla not birakmak.
            // Not mesaj olarak GITMIYOR — karsi tarafin arama ekraninda
            // gorunuyor, cunku istenen buydu.
            quickBox.removeAllItems()
            quickBox.addItem(withTitle: L("Mesajla reddet…", "Decline with a note…"))
            quickBox.addItems(withTitles: QuickReplies.all)
            quickBox.addItem(withTitle: L("Kendi metnim…", "My own text…"))
            quickBox.isHidden = false

        case .calling(let p):
            peer = p
            show(name(p), L("Aranıyor…", "Ringing…"))
            setButtons([("phone.down.fill", L("Kapat", "Hang up"),
                         #selector(hangUp), NSColor.systemRed)])
            quickBox.isHidden = true

        case .connecting(let p):
            show(name(p), L("Bağlanılıyor…", "Connecting…"))
            setButtons([("phone.down.fill", L("Kapat", "Hang up"),
                         #selector(hangUp), NSColor.systemRed)])
            quickBox.isHidden = true

        case .active(let p, let video):
            show(name(p), L("Görüşme sürüyor", "In call"))
            // GUVENLIK NUMARASI. Sunucu numara-kimlik eslemesinde
            // yalan soylerse araya girebilir; buna karsi tek gercek
            // savunma iki tarafin AYNI sayiyi gormesi. Sayi
            // kimliklerden turetiliyor, sunucudan degil.
            noteLabel.stringValue = L("Güvenlik numarası: ", "Safety number: ")
                + SafetyNumber.compute(SignalHub.shared.id, p)
            noteLabel.textColor = .tertiaryLabelColor
            noteLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            noteLabel.isHidden = false
            noteLabel.toolTip = L("Karşı taraftaki sayıyla aynıysa aranızda kimse yok.",
                                  "If it matches the other side, nobody is in between.")
            setButtons([
                (CallAudio.shared.micMuted ? "mic.slash.fill" : "mic.fill",
                 CallAudio.shared.micMuted ? L("Mikrofon kapalı", "Mic off")
                                           : L("Mikrofon", "Mic"),
                 #selector(toggleMic), NSColor.secondaryLabelColor),
                (CallAudio.shared.speakerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                 CallAudio.shared.speakerMuted ? L("Ses kapalı", "Muted")
                                               : L("Ses", "Sound"),
                 #selector(toggleSpeaker), NSColor.secondaryLabelColor),
            ] + (video ? [
                (CallVideo.shared.cameraOff ? "video.slash.fill" : "video.fill",
                 CallVideo.shared.cameraOff ? L("Kamera kapalı", "Camera off")
                                            : L("Kamera", "Camera"),
                 #selector(toggleCamera), NSColor.secondaryLabelColor),
            ] : []) + [
                ("phone.down.fill", L("Kapat", "Hang up"),
                 #selector(hangUp), NSColor.systemRed),
            ])
            quickBox.isHidden = true

        case .ended(let reason, let note):
            videoView.isHidden = true
            onScreen = nil
            stateLabel.stringValue = text(for: reason)
            // Karsi tarafin biraktigi not BURADA gorunuyor: kapanma
            // ekrani birkac saniye duruyor ve okunacak yer orasi.
            noteLabel.stringValue = note ?? ""
            noteLabel.isHidden = (note ?? "").isEmpty
            setButtons([])
            quickBox.isHidden = true
        }
    }

    private func text(for r: CallEngine.EndReason) -> String {
        switch r {
        case .hangup:      return L("Arama bitti", "Call ended")
        case .declined:    return L("Reddedildi", "Declined")
        case .busy:        return L("Meşgul", "Busy")
        case .unreachable: return L("Ulaşılamıyor", "Unreachable")
        case .failed(let why):
            return why == "nopath"
                ? L("Doğrudan bağlantı kurulamadı (ağ engelliyor)",
                    "Could not connect directly (the network blocks it)")
                : L("Bağlanılamadı", "Could not connect")
        }
    }

    private func show(_ who: String, _ state: String) {
        // Goruntu gelene kadar avatar gorunsun.
        avatar.isHidden = !videoView.isHidden
        noteLabel.textColor = .systemOrange
        noteLabel.font = .systemFont(ofSize: 12)
        avatar.initial = String(who.prefix(1)).uppercased()
        avatar.seed = who.hashValue
        nameLabel.stringValue = who
        stateLabel.stringValue = state
        noteLabel.isHidden = true
        if window?.isVisible != true {
            showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func setButtons(_ items: [(String, String, Selector, NSColor)]) {
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (symbol, title, sel, color) in items {
            let b = NSButton(title: " " + title, target: self, action: sel)
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            b.imagePosition = .imageLeading
            b.bezelStyle = .rounded
            b.contentTintColor = color
            buttons.addArrangedSubview(b)
        }
        buttons.isHidden = items.isEmpty
    }

    @objc private func accept() { CallEngine.shared.accept() }

    /// Gorusme denetimleri. Durum degisince dugmeler yeniden
    /// cizilsin diye o anki durumu tekrar uyguluyoruz.
    @objc private func toggleMic() {
        CallAudio.shared.micMuted.toggle()
        apply(CallEngine.shared.state, name: resolveName)
    }
    @objc private func toggleSpeaker() {
        CallAudio.shared.speakerMuted.toggle()
        apply(CallEngine.shared.state, name: resolveName)
    }
    @objc private func toggleCamera() {
        CallVideo.shared.setCameraOff(!CallVideo.shared.cameraOff)
        apply(CallEngine.shared.state, name: resolveName)
    }
    @objc private func hangUp() { CallEngine.shared.hangUp() }
    @objc private func decline() { CallEngine.shared.decline() }

    @objc private func quickPicked() {
        let i = quickBox.indexOfSelectedItem
        guard i > 0 else { return }
        let replies = QuickReplies.all
        if i <= replies.count {
            CallEngine.shared.decline(note: replies[i - 1])
            return
        }
        // "Kendi metnim…"
        let a = NSAlert()
        a.messageText = L("Reddederken not bırak", "Decline with a note")
        a.informativeText = L("Karşı tarafın arama ekranında görünür.",
                              "It appears on the caller's call screen.")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        a.accessoryView = f
        a.addButton(withTitle: L("Reddet", "Decline"))
        a.addButton(withTitle: L("Vazgeç", "Cancel"))
        if a.runModal() == .alertFirstButtonReturn {
            let text = f.stringValue.trimmingCharacters(in: .whitespaces)
            CallEngine.shared.decline(note: text.isEmpty ? nil : text)
            // Kullanicinin yazdigi metni listeye EKLE: ikinci kez
            // yazmak zorunda kalmasin.
            if !text.isEmpty, !QuickReplies.all.contains(text) {
                QuickReplies.all = (QuickReplies.all + [text]).suffix(8).map { $0 }
            }
        } else {
            quickBox.selectItem(at: 0)
        }
    }
}
