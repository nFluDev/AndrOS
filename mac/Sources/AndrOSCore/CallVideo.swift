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
    private var ready = false
    private var pts: UInt64 = 0
    private var key: SymmetricKey?
    private var direction: UInt8 = 3
    private var running = false

    private init() {}

    public func start(key k: SymmetricKey, iAmLower: Bool) {
        stop()
        key = k
        direction = iAmLower ? 3 : 4
        running = true
        decoder.onFrame = { [weak self] px, _ in self?.onRemoteFrame?(px) }
    }

    public func stop() {
        running = false
        key = nil
        ready = false
        lock.lock(); assembly.removeAll(); lock.unlock()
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
