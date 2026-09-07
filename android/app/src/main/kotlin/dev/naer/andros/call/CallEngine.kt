package dev.naer.andros.call

import android.content.Context
import android.util.Log
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.UUID
import kotlin.concurrent.thread

/**
 * Arama: davet, kabul, ret ve dogrudan baglantinin kurulmasi.
 *
 * Mac tarafindaki `CallEngine` ile AYNI protokol; ikisi birbirini
 * arayabilsin diye ileti adlari ve delik acma paketleri birebir ayni.
 *
 * Sinyal sunucusu YALNIZCA tanistiriyor: davet ve cevap onun uzerinden
 * sifreli zarfla gidiyor, ses ve goruntu iki cihaz arasinda DOGRUDAN
 * akiyor.
 */
class CallEngine private constructor(private val ctx: Context) {

    sealed class State {
        object Idle : State()
        data class Calling(val peer: String) : State()
        data class Ringing(val peer: String, val video: Boolean) : State()
        data class Connecting(val peer: String) : State()
        data class Active(val peer: String, val video: Boolean) : State()
        data class Ended(val reason: String, val note: String?) : State()
    }

    @Volatile var state: State = State.Idle
        private set

    var onState: ((State) -> Unit)? = null

    private val hub = Hub.get(ctx)
    private var callID = ""
    private var peer = ""
    /// Gecmise dogru sure yazabilmek icin.
    private var connectedAt = 0L
    private var outgoing = false
    private val history by lazy { CallHistory(ctx) }
    private var wantsVideo = false
    private var socket: DatagramSocket? = null
    private var remote: Pair<String, Int>? = null
    @Volatile private var punching = false
    /// Delik paketi GONDERME dongusu. Alici dongu ayri: baglanti
    /// kurulunca gondermeyi kesiyoruz ama dinlemeyi kesmiyoruz, cunku
    /// ses de ayni soketten geliyor.
    @Volatile private var punchingSend = false
    private var audio: CallAudio? = null
    private var video: CallVideo? = null
    @Volatile private var announced = false
    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private var ringTimeout: Runnable? = null

    // MARK: - Baslatma

    fun call(peerId: String, video: Boolean) {
        if (state !is State.Idle) return
        callID = UUID.randomUUID().toString()
        peer = peerId
        outgoing = true
        connectedAt = 0L
        wantsVideo = video
        set(State.Calling(peerId))
        thread(isDaemon = true, name = "andros-call-invite") {
            prepareSocket()
            // Dis adresi ONCEDEN ogreniyoruz: davetle birlikte gondermek,
            // karsi taraf kabul ettigi an delik acmayi baslatiyor.
            val addr = socket?.let { Stun.discover(it) }
            val payload = JSONObject().put("t", "call.invite")
                .put("cid", callID).put("video", video)
            addr?.let { payload.put("addr", JSONObject().put("ip", it.host).put("port", it.port)) }
            hub.sendCall(peerId, payload)
        }
        armTimeout(45_000)
    }

    fun accept() {
        val s = state as? State.Ringing ?: return
        cancelTimeout()
        wantsVideo = s.video
        set(State.Connecting(s.peer))
        thread(isDaemon = true, name = "andros-call-accept") {
            prepareSocket()
            val addr = socket?.let { Stun.discover(it) }
            val payload = JSONObject().put("t", "call.accept").put("cid", callID)
            addr?.let { payload.put("addr", JSONObject().put("ip", it.host).put("port", it.port)) }
            hub.sendCall(s.peer, payload)
            startPunching()
        }
    }

    /**
     * Reddet. `note` verilirse karsi tarafin ARAMA EKRANINDA gorunur —
     * mesaj olarak GITMEZ; kullanici "donecegim" deyip kapatinca karsi
     * taraf bunu kapanma ekraninda okuyor.
     */
    fun decline(note: String? = null) {
        val s = state as? State.Ringing ?: return
        cancelTimeout()
        val payload = JSONObject().put("t", "call.reject").put("cid", callID)
            .put("reason", "declined")
        if (!note.isNullOrBlank()) payload.put("note", note)
        hub.sendCall(s.peer, payload)
        finish("declined", null)
    }

    fun hangUp() {
        if (peer.isEmpty()) return
        hub.sendCall(peer, JSONObject().put("t", "call.end").put("cid", callID))
        finish("hangup", null)
    }

    // MARK: - Gelen iletiler

    fun handle(from: String, m: JSONObject) {
        val cid = m.optString("cid")
        when (m.optString("t")) {
            "call.invite" -> {
                // MESGULSEK reddet: sessizce yutmak, arayan tarafta
                // sonsuz calan bir ekran birakirdi.
                if (state !is State.Idle) {
                    hub.sendCall(from, JSONObject().put("t", "call.reject")
                        .put("cid", cid).put("reason", "busy"))
                    return
                }
                callID = cid
                peer = from
                outgoing = false
                connectedAt = 0L
                remote = addressOf(m)
                set(State.Ringing(from, m.optBoolean("video")))
                armTimeout(45_000)
            }
            "call.accept" -> {
                if (cid != callID || state !is State.Calling) return
                cancelTimeout()
                remote = addressOf(m)
                set(State.Connecting(from))
                thread(isDaemon = true, name = "andros-call-punch") { startPunching() }
            }
            "call.reject" -> {
                if (cid != callID) return
                finish(if (m.optString("reason") == "busy") "busy" else "declined",
                       m.optString("note").takeIf { it.isNotEmpty() })
            }
            "call.end" -> { if (cid == callID) finish("hangup", null) }
        }
    }

    // MARK: - Dogrudan baglanti

    private fun prepareSocket() {
        runCatching { socket?.close() }
        socket = runCatching { Stun.makeSocket() }.getOrNull()
    }

    private fun addressOf(m: JSONObject): Pair<String, Int>? {
        val a = m.optJSONObject("addr") ?: return null
        val ip = a.optString("ip")
        val port = a.optInt("port")
        return if (ip.isEmpty() || port == 0) null else ip to port
    }

    /**
     * NAT'ta delik acma.
     *
     * Iki taraf da otekine paket yolluyor; ilk paketler dusuyor ama
     * giden paket donus icin delik aciyor. GELEN her pakete ONAY
     * yolluyoruz ve onay gelmeden gondermeyi kesmiyoruz: Mac tarafinda
     * olculdu, bir taraf alir almaz susunca oteki hicbir sey alamiyor
     * ve "yol yok" diyor.
     */
    private fun startPunching() {
        val sock = socket ?: return finish("failed", null)
        val r = remote ?: return finish("failed", null)
        punching = true
        announced = false

        thread(isDaemon = true, name = "andros-punch-recv") {
            val buf = ByteArray(256)
            runCatching { sock.soTimeout = 12_000 }
            while (punching) {
                val p = DatagramPacket(buf, buf.size)
                val ok = runCatching { sock.receive(p); true }.getOrDefault(false)
                if (!ok) break
                // MEDYA. Bu dongu soketin TEK alicisi; sesin kendi
                // dongusu olsaydi paketleri birbirinden calarlardi.
                if (p.length > 5 && p.data[0] == 0x01.toByte()) {
                    audio?.ingest(p.data, p.length)
                    continue
                }
                if (p.length > 9 && p.data[0] == CallVideo.PACKET_TYPE) {
                    video?.ingest(p.data, p.length)
                    continue
                }
                val text = String(p.data, 0, p.length)
                val src = p.address.hostAddress to p.port
                when {
                    text.startsWith("ANDROS-PUNCH-ACK") -> {
                        // Dongu DEVAM ediyor: medya da buradan geciyor.
                        remote = src; punchingSend = false; markConnected()
                    }
                    text.startsWith("ANDROS-PUNCH") -> {
                        // Biz aldik ama o bizi almamis olabilir: ONAY
                        // yolla ve gondermeye DEVAM et.
                        remote = src
                        send(sock, src, "ANDROS-PUNCH-ACK")
                        markConnected()
                    }
                }
            }
        }

        punchingSend = true
        thread(isDaemon = true, name = "andros-punch-send") {
            var n = 0
            while (punchingSend && n < 40) {
                send(sock, remote ?: r, "ANDROS-PUNCH")
                if (n == 0) Log.i(TAG, "delik aciliyor: ${r.first}:${r.second}")
                n++
                Thread.sleep(200)
            }
            // Sekiz saniye sonunda hala sessizse basarisiz. Simetrik
            // NAT ve operator CGNAT'inda olabiliyor; rolemiz yok.
            if (punchingSend && state is State.Connecting) finish("nopath", null)
            punchingSend = false
        }
    }

    private fun send(sock: DatagramSocket, to: Pair<String, Int>, text: String) {
        runCatching {
            val b = text.toByteArray()
            sock.send(DatagramPacket(b, b.size, InetAddress.getByName(to.first), to.second))
        }
    }

    private fun markConnected() {
        if (announced) return
        announced = true
        connectedAt = System.currentTimeMillis()
        Log.i(TAG, "dogrudan baglanti kuruldu")
        // Ses HEMEN baslasin: "gorusme suruyor" deyip sessiz kalmak,
        // baglanti kurulmamis gibi hissettiriyor.
        val sock = socket
        val r = remote
        val target = (state as? State.Connecting)?.peer ?: peer
        val k = hub.sharedKey(target)
        if (sock != null && r != null && k != null) {
            val a = CallAudio(sock)
            audio = a
            a.start(r, k, hub.id < target)
            // Goruntu yalniz GORUNTULU aramada: sesli aramada kamera
            // acmak hem gereksiz hem kullanicinin beklemedigi sey.
            if (wantsVideo) {
                val v = CallVideo(ctx, sock)
                video = v
                v.setDisplaySurface(pendingSurface)
                v.start(r, k, hub.id < target)
            }
            setInCallMode(true)
        } else {
            Log.w(TAG, "ortak anahtar yok, ses acilamadi")
        }
        (state as? State.Connecting)?.let { set(State.Active(it.peer, wantsVideo)) }
    }

    /// Sistem "gorusmedeyiz" bilsin: ses yonlendirmesi, yanki
    /// bastirma ve ses tuslarinin gorusme seviyesini degistirmesi
    /// buna bagli.
    private fun setInCallMode(on: Boolean) {
        runCatching {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            am.mode = if (on) android.media.AudioManager.MODE_IN_COMMUNICATION
                      else android.media.AudioManager.MODE_NORMAL
        }
    }

    /// Gelen goruntunun cizilecegi yuzey. Ekran acilip kapandikca
    /// degisiyor, o yuzden motorda tutuluyor.
    private var pendingSurface: android.view.Surface? = null

    fun setVideoSurface(surface: android.view.Surface?) {
        pendingSurface = surface
        video?.setDisplaySurface(surface)
    }

    /// Gorusme sirasindaki denetimler.
    fun setMicMuted(muted: Boolean) { audio?.micMuted = muted }
    fun setSpeakerMuted(muted: Boolean) { audio?.speakerMuted = muted }
    fun setCameraOff(off: Boolean) { video?.setCameraOff(off) }
    val micMuted: Boolean get() = audio?.micMuted ?: false
    val speakerMuted: Boolean get() = audio?.speakerMuted ?: false
    val cameraOff: Boolean get() = video?.cameraOff ?: false

    // MARK: - Bitis

    private fun armTimeout(ms: Long) {
        cancelTimeout()
        val r = Runnable {
            if (state is State.Ringing || state is State.Calling) {
                if (peer.isNotEmpty()) {
                    hub.sendCall(peer, JSONObject().put("t", "call.end").put("cid", callID))
                }
                finish("hangup", null)
            }
        }
        ringTimeout = r
        main.postDelayed(r, ms)
    }

    private fun cancelTimeout() { ringTimeout?.let { main.removeCallbacks(it) }; ringTimeout = null }

    private fun finish(reason: String, note: String?) {
        // GECMISE YAZ. Bu aramalar operatorden gecmiyor, telefonun
        // kendi arama kaydinda hic gorunmuyorlar.
        if (peer.isNotEmpty()) {
            val secs = if (connectedAt > 0)
                ((System.currentTimeMillis() - connectedAt) / 1000).toInt() else 0
            runCatching {
                history.add(peer, outgoing, connectedAt > 0, secs, note)
            }
        }
        connectedAt = 0L
        cancelTimeout()
        audio?.stop(); audio = null
        video?.stop(); video = null
        setInCallMode(false)
        punching = false
        punchingSend = false
        runCatching { socket?.close() }
        socket = null
        remote = null
        peer = ""
        callID = ""
        announced = false
        set(State.Ended(reason, note))
        // Kapanma ekrani birkac saniye duruyor: hizli mesaj orada
        // okunuyor.
        main.postDelayed({ if (state is State.Ended) set(State.Idle) }, 4000)
    }

    private fun set(s: State) {
        state = s
        Log.i(TAG, "arama durumu: $s")
        main.post { onState?.invoke(s) }
    }

    companion object {
        private const val TAG = "AndrOS.Call"
        @Volatile private var instance: CallEngine? = null
        fun get(ctx: Context): CallEngine = instance ?: synchronized(this) {
            instance ?: CallEngine(ctx.applicationContext).also { instance = it }
        }

        /// Hizli cevaplar. Kullanici kendi metnini de ekleyebiliyor.
        fun quickReplies(ctx: Context): List<String> {
            val saved = ctx.getSharedPreferences("andros", Context.MODE_PRIVATE)
                .getStringSet("quickReplies", null)
            return saved?.toList() ?: listOf("Şimdi konuşamam", "Döneceğim",
                                             "Toplantıdayım", "Yoldayım")
        }

        fun addQuickReply(ctx: Context, text: String) {
            val prefs = ctx.getSharedPreferences("andros", Context.MODE_PRIVATE)
            val set = LinkedHashSet(quickReplies(ctx))
            set.add(text)
            prefs.edit().putStringSet("quickReplies", set.take(8).toSet()).apply()
        }
    }
}
