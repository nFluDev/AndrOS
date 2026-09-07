import Foundation
import CryptoKit

/// AndrOS aramalarinin gecmisi.
///
/// Telefonun kendi arama kaydindan AYRI: bu aramalar operatorden
/// gecmiyor, dolayisiyla telefon onlari hic gormuyor. Kayit bizde
/// degilse hicbir yerde yok — sunucu da tutmuyor.
public final class CallHistory {

    public static let shared = CallHistory()

    public struct Entry: Codable, Identifiable, Hashable {
        public let id: String
        public let peer: String
        /// Biz mi aradik?
        public let outgoing: Bool
        /// Gorusme gerceklesti mi (kabul edilip baglandi mi)?
        public let connected: Bool
        public let at: Date
        /// Saniye. Baglanmadiysa 0.
        public let seconds: Int
        /// Reddedilirken birakilan not.
        public let note: String?
    }

    private var entries: [Entry] = []
    private let lock = NSLock()

    private static var file: URL {
        if let custom = ProcessInfo.processInfo.environment["ANDROS_CALLS"] {
            return URL(fileURLWithPath: custom)
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("AndrOS", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("calls.json")
    }

    private init() {
        if let d = try? Data(contentsOf: Self.file),
           let list = try? JSONDecoder().decode([Entry].self, from: d) { entries = list }
    }

    public func all() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.sorted { $0.at > $1.at }
    }

    public func add(peer: String, outgoing: Bool, connected: Bool,
                    seconds: Int, note: String?) {
        let e = Entry(id: UUID().uuidString, peer: peer, outgoing: outgoing,
                      connected: connected, at: Date(), seconds: seconds, note: note)
        lock.lock()
        entries.append(e)
        // Sinirsiz buyumesin: son 500 arama yeter.
        if entries.count > 500 { entries.removeFirst(entries.count - 500) }
        let snapshot = entries
        lock.unlock()
        if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: Self.file) }
    }
}

/// Guvenlik numarasi: araya girilmedigini dogrulamanin TEK yolu.
///
/// Sunucu `numara -> kimlik` eslemesini tutuyor ve yalan soylerse araya
/// girebilir — bu tasarimin bilinen ve kacinilmaz zayifligi. Buna karsi
/// tek gercek savunma, iki kullanicinin ayni sayiyi gormesi: sayi
/// KIMLIKLERDEN turetiliyor, sunucudan degil. Farkli cikiyorsa
/// aradaki baglanti oldugu gibi degil.
///
/// Sayi iki kimlikten SIRALI turetiliyor, yani iki tarafta da ayni.
public enum SafetyNumber {

    /// Bes haneli alti obek — telefonda sesli okunabilir uzunluk.
    public static func compute(_ a: String, _ b: String) -> String {
        let joined = a < b ? a + b : b + a
        let digest = Array(SHA256.hash(data: Data(joined.utf8)))
        var groups: [String] = []
        for i in stride(from: 0, to: 30, by: 5) {
            let chunk = digest[i..<min(i + 5, digest.count)]
            let n = chunk.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFFF }
            groups.append(String(format: "%05d", n % 100_000))
        }
        return groups.joined(separator: " ")
    }
}
