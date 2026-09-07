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
    /// Paketler ag yuzunden duzensiz araliklarla geliyor; dogrudan
    /// calmak citirti demek. Kucuk bir tampon (60 ms) bunu duzeltiyor;
    /// buyutmek gecikme ekler, kucultmek citirti.
    private var jitter: [Int16] = []
    private let jitterLock = NSLock()
    private let jitterTarget = frameSamples * 3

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
        jitterLock.lock(); jitter.removeAll(); jitterLock.unlock()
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
                // Kuyruk bosalirsa SESSIZLIK koyuyoruz; eski orneği
                // tekrarlamak metalik bir yanki yapiyor.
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

    private func sendFrame(_ samples: [Int16]) {
        guard let key, let r = remote, socket >= 0 else { return }
        var payload = Data(capacity: samples.count)
        for s in samples { payload.append(MuLaw.encode(s)) }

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
                                           direction: dir, seq: seq) else { return }
        var samples = [Int16](); samples.reserveCapacity(plain.count)
        for byte in plain { samples.append(MuLaw.decode(byte)) }
        jitterLock.lock()
        jitter.append(contentsOf: samples)
        // Kuyruk siserse gecikme birikiyor: fazlasini AT. Gec kalmis
        // sesi calmak, atlamaktan daha kotu.
        if jitter.count > Self.frameSamples * 12 {
            jitter.removeFirst(jitter.count - Self.frameSamples * 6)
        }
        jitterLock.unlock()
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
