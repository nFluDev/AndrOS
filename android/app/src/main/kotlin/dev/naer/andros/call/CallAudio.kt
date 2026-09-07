package dev.naer.andros.call

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.util.Log
import org.bouncycastle.crypto.modes.ChaCha20Poly1305
import org.bouncycastle.crypto.params.AEADParameters
import org.bouncycastle.crypto.params.KeyParameter
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import kotlin.concurrent.thread

/**
 * Gorusmenin sesi (telefon tarafi).
 *
 * Mac tarafiyla BIREBIR ayni bicim: 16 kHz tek kanal, 20 ms cerceve,
 * G.711 mu-law, ChaCha20-Poly1305 ile sifreli. Bicim tutmazsa iki uc
 * birbirini duymuyor, o yuzden ikisi de ayni sabitleri kullaniyor.
 *
 * Ses SUNUCUDAN GECMIYOR: delik acmayla kurulan UDP soketi uzerinden
 * dogrudan karsi cihaza gidiyor.
 */
class CallAudio(private val socket: DatagramSocket) {

    companion object {
        private const val TAG = "AndrOS.CallAudio"
        const val SAMPLE_RATE = 16_000
        const val FRAME_SAMPLES = 320          // 20 ms
    }

    @Volatile private var running = false
    @Volatile var micMuted = false
    @Volatile var speakerMuted = false

    private var record: AudioRecord? = null
    private var track: AudioTrack? = null
    private var remote: Pair<String, Int>? = null
    private var key: ByteArray? = null
    private var sendDirection: Byte = 1
    private var sendSeq = 0L

    @SuppressLint("MissingPermission")
    fun start(remote: Pair<String, Int>, key: ByteArray, iAmLower: Boolean) {
        stop()
        this.remote = remote
        this.key = key
        // Iki yon AYNI anahtari kullaniyor; nonce uzaylari ayrilmazsa
        // ayni nonce iki kez kullanilir ve sifreleme coker.
        sendDirection = if (iAmLower) 1 else 2
        sendSeq = 0
        synchronized(queueLock) {
            frames.clear(); playhead = 0; lastFrame = null
            received = 0; lost = 0; redundant = false; previousFrame = null
        }
        running = true

        val minIn = AudioRecord.getMinBufferSize(SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val r = runCatching {
            AudioRecord(
                // VOICE_COMMUNICATION: yanki ve gurultu bastirma
                // burada sistemden geliyor. MIC ile alsak karsi taraf
                // kendi sesini yanki olarak duyardi.
                MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(minIn, FRAME_SAMPLES * 8))
        }.getOrNull()
        if (r == null || r.state != AudioRecord.STATE_INITIALIZED) {
            Log.w(TAG, "mikrofon acilamadi"); return
        }
        record = r

        val minOut = AudioTrack.getMinBufferSize(SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val t = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build())
            .setAudioFormat(AudioFormat.Builder()
                .setSampleRate(SAMPLE_RATE)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .build())
            .setBufferSizeInBytes(maxOf(minOut, FRAME_SAMPLES * 8))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        track = t

        r.startRecording()
        t.play()
        thread(isDaemon = true, name = "andros-call-mic") { capture() }
        thread(isDaemon = true, name = "andros-call-play") { playback() }
        Log.i(TAG, "gorusme sesi acildi -> ${remote.first}:${remote.second}")
    }

    fun stop() {
        if (!running) return
        running = false
        runCatching { record?.stop(); record?.release() }; record = null
        runCatching { track?.stop(); track?.release() }; track = null
        key = null
    }

    // MARK: - Mikrofon

    private fun capture() {
        val buf = ShortArray(FRAME_SAMPLES)
        while (running) {
            val r = record ?: break
            val n = r.read(buf, 0, buf.size)
            if (n <= 0) continue
            if (micMuted) continue
            send(buf, n)
        }
    }

    /// Onceki kareyi de yolluyor muyuz?
    ///
    /// Tek paketlik kayiplar konusmada en cok duyulan seydir; bir
    /// sonraki pakete onceki kareyi eklemek onlari GORUNMEZ yapiyor.
    /// Bedeli bant genisliginin iki katina cikmasi, o yuzden HER ZAMAN
    /// degil: yalniz gercekten kayip olculunce aciliyor.
    @Volatile private var redundant = false
    private var previousFrame: ByteArray? = null

    private fun send(samples: ShortArray, count: Int) {
        val k = key ?: return
        val to = remote ?: return
        val current = ByteArray(count)
        for (i in 0 until count) current[i] = MuLaw.encode(samples[i])

        val prev = previousFrame
        val withPrev = redundant && prev != null
        val payload = ByteArray(1 + count + if (withPrev) prev!!.size else 0)
        payload[0] = if (withPrev) 1 else 0
        System.arraycopy(current, 0, payload, 1, count)
        if (withPrev) System.arraycopy(prev!!, 0, payload, 1 + count, prev.size)
        previousFrame = current
        sendSeq++
        val sealed = MediaCrypto.seal(payload, k, sendDirection, sendSeq) ?: return

        val packet = ByteArray(5 + sealed.size)
        packet[0] = 0x01
        packet[1] = (sendSeq ushr 24).toByte()
        packet[2] = (sendSeq ushr 16).toByte()
        packet[3] = (sendSeq ushr 8).toByte()
        packet[4] = sendSeq.toByte()
        System.arraycopy(sealed, 0, packet, 5, sealed.size)
        runCatching {
            socket.send(DatagramPacket(packet, packet.size,
                InetAddress.getByName(to.first), to.second))
        }
    }

    // MARK: - Hoparlor

    /**
     * Gelen medya paketi.
     *
     * KENDI ALICI DONGUSU YOK: soket delik acmadan geliyor ve
     * `CallEngine` zaten onu dinliyor. Ayni sokette iki alici olsaydi
     * paketleri birbirinden calarlardi.
     */
    fun ingest(packet: ByteArray, length: Int) {
        if (!running || length <= 5 || packet[0] != 0x01.toByte()) return
        val k = key ?: return
        val seq = ((packet[1].toLong() and 0xFF) shl 24) or
                  ((packet[2].toLong() and 0xFF) shl 16) or
                  ((packet[3].toLong() and 0xFF) shl 8) or
                  (packet[4].toLong() and 0xFF)
        val dir: Byte = if (sendDirection == 1.toByte()) 2 else 1
        val plain = MediaCrypto.open(packet.copyOfRange(5, length), k, dir, seq) ?: return
        if (plain.size <= 1) return

        val hasPrevious = plain[0] == 1.toByte()
        val frameLen = if (hasPrevious) (plain.size - 1) / 2 else plain.size - 1
        if (frameLen <= 0) return

        synchronized(queueLock) {
            store(seq, plain.copyOfRange(1, 1 + frameLen))
            // Onceki kare de geldiyse kaybolmus olabilecek yeri doldur.
            if (hasPrevious && seq > 1 && !frames.containsKey(seq - 1) && seq - 1 >= playhead) {
                store(seq - 1, plain.copyOfRange(1 + frameLen, plain.size))
            }
            received++
        }
        updateStats()
    }

    /**
     * Gelen kareler SIRA NUMARASIYLA saklaniyor.
     *
     * Once geldigi gibi calmak denendi ve yanlisti: sirasi bozulan
     * paket sesi bozuyor, kayip paket ise sessizlik deligi birakiyordu.
     */
    private val frames = HashMap<Long, ShortArray>()
    private val queueLock = Any()
    private var playhead = 0L
    private var lastFrame: ShortArray? = null
    /// Kac kare ONDEN bekletiliyor; ag kotulestikce buyuyor.
    @Volatile private var depth = 3
    private var received = 0
    private var lost = 0
    private var statWindow = System.currentTimeMillis()

    private fun store(seq: Long, mulaw: ByteArray) {
        if (seq < playhead || frames.containsKey(seq)) return
        val out = ShortArray(mulaw.size)
        for (i in mulaw.indices) out[i] = MuLaw.decode(mulaw[i])
        frames[seq] = out
        if (playhead == 0L) playhead = seq
        // Kuyruk siserse gecikme birikiyor: ONE atla. Gec kalmis sesi
        // calmak, atlamaktan kotu.
        if (frames.size > depth + 8) {
            val newest = frames.keys.max()
            val target = newest - depth
            frames.keys.filter { it < target }.forEach { frames.remove(it) }
            playhead = target
        }
    }

    /// Kayip orani yuksekse yedekli gonderimi ac, dusunce kapat.
    private fun updateStats() {
        val now = System.currentTimeMillis()
        if (now - statWindow < 5000) return
        val total = received + lost
        val ratio = if (total > 0) lost.toDouble() / total else 0.0
        if (ratio > 0.02 && !redundant) {
            redundant = true
            Log.i(TAG, "kayip %${"%.1f".format(ratio * 100)} — yedekli gonderim acildi")
        } else if (ratio < 0.005 && redundant) {
            redundant = false
            Log.i(TAG, "ag duzeldi — yedekli gonderim kapandi")
        }
        depth = if (ratio > 0.05) 6 else if (ratio > 0.01) 4 else 3
        received = 0; lost = 0; statWindow = now
    }

    /**
     * Calma dongusu.
     *
     * Kareleri SIRAYLA tuketiyor. Eksik kare varsa ve yeterince
     * bekledik ise sessizlik yerine son karenin SONEN halini caliyor —
     * kesik kesik duyulmasindansa kisa bir uzatma cok daha az belli
     * ediyor.
     */
    private fun playback() {
        while (running) {
            val next: ShortArray? = synchronized(queueLock) {
                val f = frames.remove(playhead)
                if (f != null) { lastFrame = f; playhead++; f }
                else if (frames.size >= depth) {
                    lost++
                    playhead++
                    val last = lastFrame
                    if (last == null) ShortArray(FRAME_SAMPLES)
                    else ShortArray(last.size) { i ->
                        (last[i] * (1 - i.toDouble() / last.size) * 0.7).toInt().toShort()
                    }
                } else null
            }
            if (next == null) { Thread.sleep(5); continue }
            if (!speakerMuted) runCatching { track?.write(next, 0, next.size) }
            else Thread.sleep(20)
        }
    }
}

/**
 * G.711 mu-law — Mac tarafindaki uygulamanin AYNISI.
 *
 * Her orneği 16 bitten 8 bite indiriyor; sessiz kisimlarda daha
 * hassas, yuksek seste daha kaba, yani kulagin duyarliligiyla ayni
 * yonde. Opus daha az yer kaplardi ama iki tarafta da govdede
 * kodlayicisi yok; AAC var ama 100-200 ms tampon tutuyor ve gorusmede
 * bu duvara konusmak gibi.
 */
object MuLaw {
    fun encode(sample: Short): Byte {
        val bias = 0x84
        val clip = 32635
        var s = sample.toInt()
        val sign = if (s < 0) 0x80 else 0
        if (sign != 0) s = -s
        if (s > clip) s = clip
        s += bias
        var exponent = 7
        var mask = 0x4000
        while (exponent > 0 && (s and mask) == 0) { exponent--; mask = mask shr 1 }
        val mantissa = (s shr (exponent + 3)) and 0x0F
        return (( (sign or (exponent shl 4) or mantissa).inv()) and 0xFF).toByte()
    }

    fun decode(byte: Byte): Short {
        val u = (byte.toInt().inv()) and 0xFF
        val sign = u and 0x80
        val exponent = (u shr 4) and 0x07
        val mantissa = u and 0x0F
        var sample = ((mantissa shl 3) + 0x84) shl exponent
        sample -= 0x84
        return (if (sign != 0) -sample else sample).toShort()
    }
}

/**
 * Medya paketlerinin sifrelenmesi — Mac tarafiyla ayni.
 *
 * Nonce SAYACTAN turetiliyor ve her yonun kendi uzayi var: iki taraf
 * ayni nonce'u kullanirsa ChaCha20-Poly1305'in guvenligi tamamen
 * kayboluyor.
 */
object MediaCrypto {

    private fun nonce(direction: Byte, seq: Long): ByteArray {
        val n = ByteArray(12)
        n[0] = direction
        for (i in 0 until 8) n[4 + i] = ((seq ushr ((7 - i) * 8)) and 0xFF).toByte()
        return n
    }

    fun seal(payload: ByteArray, key: ByteArray, direction: Byte, seq: Long): ByteArray? =
        runCatching {
            val c = ChaCha20Poly1305()
            c.init(true, AEADParameters(KeyParameter(key), 128, nonce(direction, seq)))
            val out = ByteArray(c.getOutputSize(payload.size))
            val n = c.processBytes(payload, 0, payload.size, out, 0)
            c.doFinal(out, n)
            out
        }.getOrNull()

    fun open(body: ByteArray, key: ByteArray, direction: Byte, seq: Long): ByteArray? =
        runCatching {
            if (body.size <= 16) return null
            val c = ChaCha20Poly1305()
            c.init(false, AEADParameters(KeyParameter(key), 128, nonce(direction, seq)))
            val out = ByteArray(c.getOutputSize(body.size))
            val n = c.processBytes(body, 0, body.size, out, 0)
            val total = n + c.doFinal(out, n)
            out.copyOf(total)
        }.getOrNull()
}
