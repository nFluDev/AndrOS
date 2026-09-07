import Foundation
import CoreVideo
import CryptoKit

/// Gorusmenin goruntusu (Mac tarafi).
///
/// PARCALAMA burada isin can alici yeri. H.264 karesi UDP paketine
/// sigmiyor: normal bir kare birkac kilobayt, ANAHTAR KARE 100 KB'i
/// gecebiliyor, oysa yol boyunca guvenli paket boyu ~1200 bayt. Kareyi
/// parcalayip karsida birlestirmek zorundayiz ve eksik parcasi olan
/// kare COZULEMEZ — yarim kare cozucuye verilirse goruntu bozuluyor ve
/// bir sonraki anahtar kareye kadar oyle kaliyor.
///
/// Ses ve goruntu AYNI soketten gidiyor ama nonce uzaylari ayri
/// (ses 1/2, goruntu 3/4): ayni anahtarla ayni nonce'u iki kez
/// kullanmak sifrelemenin guvenligini tamamen bitirir.
public final class CallVideo {

    public static let shared = CallVideo()

    public static let packetType: UInt8 = 0x02
    /// Yol boyunca guvenli yuk. Android tarafiyla AYNI olmali.
    public static let maxPayload = 1100

    /// Karsi taraftan gelen cozulmus kare.
    public var onRemoteFrame: ((CVPixelBuffer) -> Void)?

    private let decoder = VideoDecoder()
    private let encoder = VideoEncoder()
    private let camera = CallCamera()
    private var ready = false
    private var pts: UInt64 = 0
    private var key: SymmetricKey?
    private var direction: UInt8 = 3
    private var running = false

    /// Gonderme icin: soket ve karsi tarafin adresi. Delik acmayla
    /// kurulan sokete BASKASINI kullanmak yolu kapatir, o yuzden
    /// disaridan aliniyor.
    private var socket: Int32 = -1
    private var remote: (host: String, port: UInt16)?
    private var sendFrameSeq: UInt64 = 0
    /// Kendi kameramiz KAPALI mi? Gorusmede kapatilabiliyor.
    public private(set) var cameraOff = false

    private init() {}

    public func start(key k: SymmetricKey, iAmLower: Bool,
                      socket fd: Int32 = -1,
                      remote r: (host: String, port: UInt16)? = nil) {
        stop()
        key = k
        direction = iAmLower ? 3 : 4
        socket = fd
        remote = r
        sendFrameSeq = 0
        running = true
        decoder.onFrame = { [weak self] px, _ in self?.onRemoteFrame?(px) }

        // GONDERME: kamera -> kodlayici -> parcalama -> soket. Soket
        // verilmediyse (yalniz alma) kamera hic acilmiyor.
        if fd >= 0, r != nil {
            encoder.onEncoded = { [weak self] unit in self?.sendUnit(unit) }
            encoder.start()
            camera.onFrame = { [weak self] px in
                guard let self, !self.cameraOff else { return }
                self.encoder.encode(px)
            }
            camera.start()
        }
    }

    public func stop() {
        running = false
        camera.stop()
        encoder.stop()
        key = nil
        ready = false
        socket = -1
        remote = nil
        lock.lock(); assembly.removeAll(); lock.unlock()
    }

    /// Gorusme sirasinda kendi kamerani ac/kapa.
    public func setCameraOff(_ off: Bool) {
        cameraOff = off
        if off { camera.stop() } else if running, socket >= 0 { camera.start() }
    }

    // MARK: - Gonderme (kendi goruntumuz)

    private func sendUnit(_ unit: [UInt8]) {
        guard running, let key, let r = remote, socket >= 0 else { return }
        sendFrameSeq &+= 1
        let count = (unit.count + Self.maxPayload - 1) / Self.maxPayload
        guard count > 0, count <= 0xFFFF else { return }
        for index in 0..<count {
            let from = index * Self.maxPayload
            let len = min(Self.maxPayload, unit.count - from)
            let part = Data(unit[from..<(from + len)])
            // Her parca ayri sifreleniyor; nonce = kare*1024 + parca.
            let seq = sendFrameSeq &* 1024 &+ UInt64(index)
            guard let sealed = MediaCrypto.seal(part, key: key,
                                                direction: direction, seq: seq) else { continue }
            var packet = Data([Self.packetType])
            packet.append(UInt8(truncatingIfNeeded: sendFrameSeq >> 24))
            packet.append(UInt8(truncatingIfNeeded: sendFrameSeq >> 16))
            packet.append(UInt8(truncatingIfNeeded: sendFrameSeq >> 8))
            packet.append(UInt8(truncatingIfNeeded: sendFrameSeq))
            packet.append(UInt8(truncatingIfNeeded: index >> 8))
            packet.append(UInt8(truncatingIfNeeded: index))
            packet.append(UInt8(truncatingIfNeeded: count >> 8))
            packet.append(UInt8(truncatingIfNeeded: count))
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
    }

    // MARK: - Birlestirme

    private final class Pending {
        var parts: [Data?]
        var have = 0
        let at = Date()
        init(count: Int) { parts = Array(repeating: nil, count: count) }
    }

    private var assembly: [UInt64: Pending] = [:]
    private let lock = NSLock()

    /// Gelen goruntu parcasi.
    ///
    /// Eksik parcasi olan kare COZULEMEZ, o yuzden tam olmadan
    /// cozucuye verilmiyor. Yarim kalanlar da birikmemeli: gecikmis
    /// bir kareyi beklemek canli goruntude anlamsiz.
    public func ingest(_ packet: Data) {
        guard running, let key, packet.count > 9,
              packet[packet.startIndex] == Self.packetType else { return }
        let b = [UInt8](packet)
        let frame = UInt64(UInt32(b[1]) << 24 | UInt32(b[2]) << 16
                           | UInt32(b[3]) << 8 | UInt32(b[4]))
        let index = Int(UInt16(b[5]) << 8 | UInt16(b[6]))
        let count = Int(UInt16(b[7]) << 8 | UInt16(b[8]))
        guard count > 0, index < count else { return }

        let dir: UInt8 = direction == 3 ? 4 : 3
        let seq = frame &* 1024 &+ UInt64(index)
        guard let part = MediaCrypto.open(Data(b[9...]), key: key,
                                          direction: dir, seq: seq) else { return }

        var complete: Data?
        lock.lock()
        let p = assembly[frame] ?? Pending(count: count)
        if p.parts.count == count {
            if p.parts[index] == nil { p.parts[index] = part; p.have += 1 }
            assembly[frame] = p
            if p.have == count {
                complete = p.parts.compactMap { $0 }.reduce(Data(), +)
                assembly.removeValue(forKey: frame)
            }
        }
        // Yarim kalanlari temizle.
        let cutoff = Date().addingTimeInterval(-0.5)
        for (k, v) in assembly where v.at < cutoff || k + 4 < frame {
            assembly.removeValue(forKey: k)
        }
        lock.unlock()

        if let complete { decode(complete) }
    }

    /// ONEMLI: `decode()` yalniz oturum kurulmussa is goruyor ve
    /// oturumu kuran sey SPS/PPS. `MediaCodec` bunlari ayri bir "codec
    /// config" tamponunda yolluyor; ayrimi yapmadan her seyi
    /// `decode()`'a vermek sessiz basarisizlik demek (kamerada
    /// olculmustu: 60 paket geldi, 0 kare cozuldu).
    private func decode(_ unit: Data) {
        let bytes = [UInt8](unit)
        var hasParameters = false, hasPicture = false
        for nal in NALU.split(bytes) {
            guard let f = nal.first else { continue }
            switch f & 0x1F {
            case 7, 8: hasParameters = true
            case 1, 5: hasPicture = true
            default: break
            }
        }
        if hasParameters, decoder.setParameterSets(fromAnnexB: bytes), !ready {
            ready = true
            Log.write("görüntülü arama: çözücü kuruldu")
        }
        guard hasPicture, ready else { return }
        pts &+= 41_666                       // ~24 fps
        decoder.decode(annexB: bytes, pts: pts)
    }
}
