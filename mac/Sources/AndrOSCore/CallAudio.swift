import Foundation
import AVFoundation
import CryptoKit

/// Gorusmenin sesi.
///
/// Ses SUNUCUDAN GECMIYOR: delik acmayla kurulan UDP soketi uzerinden
/// dogrudan karsi cihaza gidiyor ve ayni ortak anahtarla sifreleniyor.
/// Sunucu sesi duyamiyor cunku sesi hic gormuyor.
///
/// CODEC SECIMI. Opus dogru cevap olurdu ama iki tarafta da govdede
/// kodlayicisi yok (Android'de MediaCodec yalniz Opus COZUCUSU veriyor,
/// macOS'ta hic yok) ve harici kutuphane eklemek istemedik. AAC var
/// ama kodlayicisi 100-200 ms tampon tutuyor; gorusmede bu duvara
/// konusmak gibi. Bu yuzden mu-law: 16 kHz'de 128 kbit/s, GECIKMESI
/// SIFIR, iki tarafta da yirmi satirlik kod. Bant genisligi Opus'a
/// gore savurgan; gecikmeyi ona tercih ettik.
public final class CallAudio {

    public static let shared = CallAudio()

    /// 20 ms cerceve: telefon aglarinin da kullandigi olcu. Daha kisa
    /// olan paket basina yuku artiriyor, daha uzun olan gecikmeyi.
    public static let sampleRate: Double = 16_000
    public static let frameSamples = 320

    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var running = false

    /// Gelen sesin bekleme kuyrugu.
    ///
    /// Paketler ag yuzunden duzensiz araliklarla VE SIRASIZ geliyor.
    /// Once geldigi gibi eklemek denendi ve yanlisti: sirasi bozulan
    /// paket sesi bozuyor, kayip paket ise sessizlik deligi biraki-
    /// yordu. Artik kareler SIRA NUMARASIYLA saklaniyor, sirayla
    /// tuketiliyor ve eksik kare KAYBOLMUS sayilmadan once kisa bir
    /// sure bekletiliyor.
    private var frames: [UInt64: [Int16]] = [:]
    private var playhead: UInt64 = 0
    private var jitter: [Int16] = []
    private let jitterLock = NSLock()
    /// Kac kare ONDEN bekletiyoruz. Buyutmek gecikme, kucultmek
    /// citirti; ag kotulestikce kendiliginden buyuyor.
    private var depth = 3
    /// Son cozulen kare — kayip paket yerine bunun sonmus hali
    /// caliniyor. Sessizlik koymak "kesik kesik" duyuluyordu.
    private var lastFrame: [Int16] = []

    // Olcum: kayip orani redundansi acip kapatiyor.
    private var received = 0
    private var lost = 0
    private var statWindow = Date()

    private var socket: Int32 = -1
    private var remote: (host: String, port: UInt16)?
    private var key: SymmetricKey?
    private var sendSeq: UInt64 = 0
    /// Iki yon AYNI anahtari kullaniyor; nonce uzaylari ayrilmazsa
    /// ayni nonce iki kez kullanilir ve sifreleme coker.
    private var sendDirection: UInt8 = 1

    public var micMuted = false
    public var speakerMuted = false

    private init() {}

    /// Gorusme baslasin. Soket delik acmadan geliyor: NAT eslemesi o
    /// sokete acildi, baskasini kullanmak yolu kapatir.
    public func start(socket fd: Int32, remote r: (host: String, port: UInt16),
                      key k: SymmetricKey, iAmLower: Bool) {
        stop()
        socket = fd
        remote = r
        key = k
        sendDirection = iAmLower ? 1 : 2
        sendSeq = 0
        jitterLock.lock()
        jitter.removeAll(); frames.removeAll(); lastFrame.removeAll()
        playhead = 0; received = 0; lost = 0; redundant = false
        previousFrame.removeAll()
        jitterLock.unlock()
        running = true
        startCapture()
        startPlayback()
        Log.write("görüşme sesi açıldı → \(r.host):\(r.port)")
    }

    public func stop() {
        guard running else { return }
        running = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        if let s = source { engine.detach(s); source = nil }
        socket = -1
        remote = nil
        key = nil
    }

    // MARK: - Mikrofon

    private func startCapture() {
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else {
            Log.write("görüşme: mikrofon yok"); return
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Self.sampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: target) else { return }

        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buf, _ in
            guard let self, self.running, !self.micMuted else { return }
            let ratio = Self.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
            else { return }
            var err: NSError?
            var fed = false
            converter.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buf
            }
            guard err == nil, out.frameLength > 0,
                  let ch = out.floatChannelData?[0] else { return }
            self.pending.append(contentsOf: (0..<Int(out.frameLength)).map {
                Self.toInt16(ch[$0])
            })
            // Tam 20 ms'lik cerceveler halinde yolluyoruz: karsi taraf
            // duzenli araliklarla kare bekliyor.
            while self.pending.count >= Self.frameSamples {
                let frame = Array(self.pending.prefix(Self.frameSamples))
                self.pending.removeFirst(Self.frameSamples)
                self.sendFrame(frame)
            }
        }
        do { try engine.start() } catch { Log.write("ses motoru: \(error)") }
    }

    private var pending: [Int16] = []

    private static func toInt16(_ f: Float) -> Int16 {
        Int16(max(-1, min(1, f)) * 32767)
    }

    // MARK: - Hoparlor

    private func startPlayback() {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: Self.sampleRate,
                                      channels: 1, interleaved: false) else { return }
        let node = AVAudioSourceNode { [weak self] _, _, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            guard let self, let ptr = list[0].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            self.jitterLock.lock()
            for i in 0..<Int(frames) {
                if self.jitter.isEmpty { self.pullNextFrame() }
                if self.jitter.isEmpty || self.speakerMuted {
                    ptr[i] = 0
                } else {
                    ptr[i] = Float(self.jitter.removeFirst()) / 32767
                }
            }
            self.jitterLock.unlock()
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        source = node
    }

    // MARK: - Ag

    /// Onceki kareyi de yolluyor muyuz?
    ///
    /// Tek paketlik kayiplar konusmada en cok duyulan seydir ve bir
    /// sonraki pakete onceki kareyi eklemek onlari GORUNMEZ yapiyor.
    /// Bedeli bant genisliginin iki katina cikmasi, o yuzden HER ZAMAN
    /// degil: yalniz gercekten kayip olcunce aciliyor.
    private var redundant = false
    private var previousFrame: [UInt8] = []

    private func sendFrame(_ samples: [Int16]) {
        guard let key, let r = remote, socket >= 0 else { return }
        var current = [UInt8](); current.reserveCapacity(samples.count)
        for s in samples { current.append(MuLaw.encode(s)) }

        // Bayrak + su anki kare (+ istege bagli onceki kare).
        var payload = Data([redundant && !previousFrame.isEmpty ? 1 : 0])
        payload.append(contentsOf: current)
        if redundant, !previousFrame.isEmpty { payload.append(contentsOf: previousFrame) }
        previousFrame = current

        sendSeq &+= 1
        guard let sealed = MediaCrypto.seal(payload, key: key,
                                            direction: sendDirection, seq: sendSeq)
        else { return }
        var packet = Data([0x01])
        var seq = UInt32(truncatingIfNeeded: sendSeq).bigEndian
        withUnsafeBytes(of: &seq) { packet.append(contentsOf: $0) }
        packet.append(sealed)

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = r.port.bigEndian
        inet_pton(AF_INET, r.host, &sin.sin_addr)
        packet.withUnsafeBytes { raw in
            _ = withUnsafePointer(to: &sin) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(socket, raw.baseAddress, raw.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Gelen medya paketi.
    ///
    /// KENDI ALICI DONGUSU YOK: soket delik acmadan geliyor ve
    /// `CallEngine` zaten onu dinliyor. Ayni sokette iki `recv`
    /// dongusu olsaydi paketleri birbirinden calarlardi — bir kismi
    /// delik dinleyicisine, bir kismi sese giderdi.
    public func ingest(_ packet: Data) {
        guard running, let key, packet.count > 5, packet[packet.startIndex] == 0x01
        else { return }
        let b = [UInt8](packet)
        let seq = UInt64(UInt32(b[1]) << 24 | UInt32(b[2]) << 16
                         | UInt32(b[3]) << 8 | UInt32(b[4]))
        let dir: UInt8 = sendDirection == 1 ? 2 : 1
        guard let plain = MediaCrypto.open(Data(b[5...]), key: key,
                                           direction: dir, seq: seq),
              plain.count > 1 else { return }

        let bytes = [UInt8](plain)
        let hasPrevious = bytes[0] == 1
        let frameLen = hasPrevious ? (bytes.count - 1) / 2 : bytes.count - 1
        guard frameLen > 0 else { return }

        jitterLock.lock()
        store(seq: seq, mulaw: Array(bytes[1..<(1 + frameLen)]))
        // Onceki kare de geldiyse, kaybolmus olabilecek yeri doldur.
        if hasPrevious, seq > 1, frames[seq - 1] == nil, seq - 1 >= playhead {
            store(seq: seq - 1, mulaw: Array(bytes[(1 + frameLen)...]))
        }
        received += 1
        jitterLock.unlock()
        updateStats()
    }

    /// Kilit ALINMIS halde cagrilir.
    private func store(seq: UInt64, mulaw: [UInt8]) {
        guard seq >= playhead else { return }          // gecmis kare: at
        guard frames[seq] == nil else { return }       // zaten var
        var samples = [Int16](); samples.reserveCapacity(mulaw.count)
        for byte in mulaw { samples.append(MuLaw.decode(byte)) }
        frames[seq] = samples
        if playhead == 0 { playhead = seq }
        // Kuyruk siserse gecikme birikiyor: ONE atla. Gec kalmis sesi
        // calmak, atlamaktan kotu.
        if frames.count > depth + 8, let newest = frames.keys.max() {
            let target = newest - UInt64(depth)
            for k in frames.keys where k < target { frames.removeValue(forKey: k) }
            playhead = target
        }
    }

    /// Kayip orani yuksekse redundansi ac, dusunce kapat.
    private func updateStats() {
        guard Date().timeIntervalSince(statWindow) > 5 else { return }
        let total = received + lost
        let ratio = total > 0 ? Double(lost) / Double(total) : 0
        if ratio > 0.02, !redundant {
            redundant = true
            Log.write(String(format: "görüşme: kayıp %%%.1f — yedekli gönderim açıldı",
                             ratio * 100))
        } else if ratio < 0.005, redundant {
            redundant = false
            Log.write("görüşme: ağ düzeldi — yedekli gönderim kapandı")
        }
        // Derinlik de aga uysun: kotu agda daha cok bekle.
        depth = ratio > 0.05 ? 6 : (ratio > 0.01 ? 4 : 3)
        received = 0; lost = 0
        statWindow = Date()
    }

    /// Bir sonraki kareyi kuyruga koyar. Kilit ALINMIS halde cagrilir.
    private func pullNextFrame() {
        guard frames.count >= depth || frames[playhead] != nil else { return }
        if let f = frames.removeValue(forKey: playhead) {
            jitter.append(contentsOf: f)
            lastFrame = f
            playhead += 1
            return
        }
        // KARE EKSIK. Yeterince bekledik (kuyrukta ondekiler birikti);
        // sessizlik yerine son karenin SONEN halini caliyoruz — kesik
        // kesik duyulmasindansa kisa bir uzatma cok daha az belli
        // ediyor.
        guard frames.count >= depth else { return }
        lost += 1
        if lastFrame.isEmpty {
            jitter.append(contentsOf: [Int16](repeating: 0, count: Self.frameSamples))
        } else {
            jitter.append(contentsOf: lastFrame.enumerated().map { i, v in
                Int16(Double(v) * (1 - Double(i) / Double(lastFrame.count)) * 0.7)
            })
        }
        playhead += 1
    }
}

/// G.711 mu-law. Telefon aglarinin onlarca yildir kullandigi bicim:
/// her orneği 16 bitten 8 bite indiriyor ve sessiz kisimlarda daha
/// hassas, yuksek seste daha kaba — kulagin duyarliligiyla ayni yonde.
public enum MuLaw {
    public static func encode(_ sample: Int16) -> UInt8 {
        let bias: Int32 = 0x84
        let clip: Int32 = 32635
        var s = Int32(sample)
        let sign: Int32 = s < 0 ? 0x80 : 0
        if sign != 0 { s = -s }
        if s > clip { s = clip }
        s += bias
        var exponent: Int32 = 7
        var mask: Int32 = 0x4000
        while exponent > 0, (s & mask) == 0 { exponent -= 1; mask >>= 1 }
        let mantissa = (s >> (exponent + 3)) & 0x0F
        return UInt8(truncatingIfNeeded: ~(sign | (exponent << 4) | mantissa))
    }

    public static func decode(_ byte: UInt8) -> Int16 {
        let u = Int32(~byte)
        let sign = u & 0x80
        let exponent = (u >> 4) & 0x07
        let mantissa = u & 0x0F
        var sample = ((mantissa << 3) + 0x84) << exponent
        sample -= 0x84
        return Int16(truncatingIfNeeded: sign != 0 ? -sample : sample)
    }
}

/// Medya paketlerinin sifrelenmesi.
///
/// Ayni ortak anahtar kullaniliyor ama nonce SAYACTAN turetiliyor ve
/// her yonun kendi uzayi var: iki taraf ayni nonce'u kullanirsa
/// ChaCha20-Poly1305'in guvenligi tamamen kayboluyor.
public enum MediaCrypto {

    private static func nonce(_ direction: UInt8, _ seq: UInt64) -> ChaChaPoly.Nonce? {
        var raw = Data([direction, 0, 0, 0])
        var s = seq.bigEndian
        withUnsafeBytes(of: &s) { raw.append(contentsOf: $0) }
        return try? ChaChaPoly.Nonce(data: raw)
    }

    public static func seal(_ payload: Data, key: SymmetricKey,
                            direction: UInt8, seq: UInt64) -> Data? {
        guard let n = nonce(direction, seq),
              let box = try? ChaChaPoly.seal(payload, using: key, nonce: n) else { return nil }
        return box.ciphertext + box.tag
    }

    public static func open(_ body: Data, key: SymmetricKey,
                            direction: UInt8, seq: UInt64) -> Data? {
        guard body.count > 16, let n = nonce(direction, seq) else { return nil }
        let cipher = body.prefix(body.count - 16)
        let tag = body.suffix(16)
        guard let box = try? ChaChaPoly.SealedBox(nonce: n, ciphertext: cipher, tag: tag)
        else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }
}
