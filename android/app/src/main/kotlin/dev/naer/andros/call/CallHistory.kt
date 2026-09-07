package dev.naer.andros.call

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.UUID

/**
 * AndrOS aramalarinin gecmisi.
 *
 * Telefonun kendi arama kaydindan AYRI: bu aramalar operatorden
 * gecmiyor, dolayisiyla telefon onlari hic gormuyor. Kayit bizde
 * degilse hicbir yerde yok — sunucu da tutmuyor.
 */
class CallHistory(ctx: Context) {

    data class Entry(val id: String, val peer: String, val outgoing: Boolean,
                     val connected: Boolean, val at: Long, val seconds: Int,
                     val note: String?)

    private val file = File(ctx.filesDir, "calls.json")
    private val entries = ArrayList<Entry>()
    private val lock = Any()

    init {
        runCatching {
            if (file.exists()) {
                val arr = JSONArray(file.readText())
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    entries.add(Entry(o.optString("id"), o.optString("peer"),
                        o.optBoolean("out"), o.optBoolean("conn"),
                        o.optLong("at"), o.optInt("sec"),
                        o.optString("note").takeIf { it.isNotEmpty() }))
                }
            }
        }
    }

    fun all(): List<Entry> = synchronized(lock) { entries.sortedByDescending { it.at } }

    fun add(peer: String, outgoing: Boolean, connected: Boolean,
            seconds: Int, note: String?) {
        synchronized(lock) {
            entries.add(Entry(UUID.randomUUID().toString(), peer, outgoing,
                              connected, System.currentTimeMillis(), seconds, note))
            // Sinirsiz buyumesin: son 500 arama yeter.
            while (entries.size > 500) entries.removeAt(0)
            save()
        }
    }

    private fun save() = runCatching {
        val arr = JSONArray()
        for (e in entries) {
            arr.put(JSONObject().put("id", e.id).put("peer", e.peer)
                .put("out", e.outgoing).put("conn", e.connected)
                .put("at", e.at).put("sec", e.seconds).put("note", e.note ?: ""))
        }
        file.writeText(arr.toString())
    }.let { Unit }
}

/**
 * Guvenlik numarasi: araya girilmedigini dogrulamanin TEK yolu.
 *
 * Sunucu `numara -> kimlik` eslemesini tutuyor ve yalan soylerse araya
 * girebilir — bu tasarimin bilinen ve kacinilmaz zayifligi. Buna karsi
 * tek gercek savunma, iki kullanicinin AYNI sayiyi gormesi: sayi
 * kimliklerden turetiliyor, sunucudan degil.
 *
 * Turetme Mac tarafiyla BIREBIR ayni; farkli olsaydi karsilastirma
 * hicbir sey ifade etmezdi.
 */
object SafetyNumber {
    fun compute(a: String, b: String): String {
        val joined = if (a < b) a + b else b + a
        val digest = MessageDigest.getInstance("SHA-256").digest(joined.toByteArray())
        val groups = ArrayList<String>()
        var i = 0
        while (i < 30) {
            var n = 0
            for (k in i until minOf(i + 5, digest.size)) {
                n = ((n * 31) + (digest[k].toInt() and 0xFF)) and 0xFFFFF
            }
            groups.add(String.format("%05d", n % 100_000))
            i += 5
        }
        return groups.joinToString(" ")
    }
}
