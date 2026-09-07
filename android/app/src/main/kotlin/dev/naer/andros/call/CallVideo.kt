package dev.naer.andros.call

import android.content.Context
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.util.Log
import android.view.Surface
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import kotlin.concurrent.thread

/**
 * Gorusmenin goruntusu.
 *
 * PARCALAMA burada isin can alici yeri. H.264 karesi UDP paketine
 * sigmiyor: normal bir kare birkac kilobayt, ANAHTAR KARE 100 KB'i
 * gecebiliyor, oysa yol boyunca guvenli paket boyu ~1200 bayt. Kareyi
 * parcalayip karsida birlestirmek zorundayiz ve eksik parcasi olan
 * kare COZULEMEZ — yarim kare cozucuye verilirse goruntu bozuluyor ve
 * bir sonraki anahtar kareye kadar oyle kaliyor.
 *
 * Ses ve goruntu AYNI soketten gidiyor ama nonce uzaylari ayri
 * (ses 1/2, goruntu 3/4): ayni anahtarla ayni nonce'u iki kez
 * kullanmak sifrelemenin guvenligini tamamen bitirir.
 */
class CallVideo(private val ctx: Context, private val socket: DatagramSocket) {

    companion object {
        private const val TAG = "AndrOS.CallVideo"
        const val PACKET_TYPE: Byte = 0x02
        /// Yol boyunca guvenli yuk. 1200 bayt, ev ve mobil aglarin
        /// neredeyse tamaminda parcalanmadan geciyor.
        const val MAX_PAYLOAD = 1100
        const val WIDTH = 640
        const val HEIGHT = 480
        const val FPS = 24
    }

    @Volatile private var running = false
    private var encoder: MediaCodec? = null
    private var inputSurface: Surface? = null
    private var camera: CameraDevice? = null
    private var remote: Pair<String, Int>? = null
    private var key: ByteArray? = null
    private var sendDirection: Byte = 3
    private var frameSeq = 0L

    private var decoder: MediaCodec? = null
    private var display: Surface? = null
    /// Cozucu SPS/PPS gelmeden kurulamiyor: `MediaCodec` bicimi
    /// bilmeden yapilandirilamiyor ve yanlis kurulan cozucu hicbir kare
    /// vermiyor — sessizce, hata da atmadan.
    private var decoderReady = false

    /**
     * Karsi tarafin goruntusunun cizilecegi yuzey.
     *
     * Cozulmus kareyi elle cizmiyoruz: `MediaCodec`'i dogrudan bu
     * yuzeye baglamak hem daha hizli hem daha az kod. Yuzey sonradan
     * gelirse cozucu o an kuruluyor.
     */
    fun setDisplaySurface(surface: Surface?) {
        display = surface
        if (surface == null) { releaseDecoder() }
    }

    fun start(remote: Pair<String, Int>, key: ByteArray, iAmLower: Boolean) {
        stop()
        this.remote = remote
        this.key = key
        sendDirection = if (iAmLower) 3 else 4
        frameSeq = 0
        running = true
        startEncoder()
    }

    /// Gorusme sirasinda kendi kamerani ac/kapa. Kapatildiginda
    /// kamera birakiliyor (isik soner); acildiginda yeniden aciliyor.
    @Volatile var cameraOff = false
        private set

    fun setCameraOff(off: Boolean) {
        cameraOff = off
        if (off) runCatching { camera?.close() }.also { camera = null }
        else if (running && inputSurface != null) openCamera()
    }

    fun stop() {
        running = false
        runCatching { camera?.close() }; camera = null
        runCatching { encoder?.stop(); encoder?.release() }; encoder = null
        runCatching { inputSurface?.release() }; inputSurface = null
        releaseDecoder()
        synchronized(assembly) { assembly.clear() }
    }

    // MARK: - Kodlama ve gonderme

    private fun startEncoder() {
        val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC,
                                                WIDTH, HEIGHT).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT,
                       MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, 800_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, FPS)
            // ANAHTAR KARE SIK: paket kaybi bir kareyi bozdugunda
            // goruntu bir sonraki anahtar kareye kadar bozuk kaliyor.
            // Iki saniye, bozuklugun ne kadar surecegini sinirliyor.
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            if (android.os.Build.VERSION.SDK_INT >= 23) {
                setInteger(MediaFormat.KEY_PRIORITY, 0)       // gercek zamanli
            }
        }
        val enc = runCatching {
            MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).also {
                it.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            }
        }.getOrNull()
        if (enc == null) { Log.w(TAG, "kodlayici kurulamadi"); return }
        inputSurface = enc.createInputSurface()
        enc.start()
        encoder = enc
        openCamera()
        thread(isDaemon = true, name = "andros-video-drain") { drain(enc) }
    }

    private fun drain(enc: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        while (running) {
            val i = runCatching { enc.dequeueOutputBuffer(info, 100_000) }.getOrDefault(-1)
            if (i < 0) continue
            val buf = runCatching { enc.getOutputBuffer(i) }.getOrNull()
            if (buf != null && info.size > 0) {
                buf.position(info.offset)
                buf.limit(info.offset + info.size)
                val unit = ByteArray(info.size)
                buf.get(unit)
                sendFrame(unit)
            }
            runCatching { enc.releaseOutputBuffer(i, false) }
        }
    }

    private fun sendFrame(unit: ByteArray) {
        val k = key ?: return
        val to = remote ?: return
        frameSeq++
        val count = (unit.size + MAX_PAYLOAD - 1) / MAX_PAYLOAD
        if (count > 0xFFFF) return
        for (index in 0 until count) {
            val from = index * MAX_PAYLOAD
            val len = minOf(MAX_PAYLOAD, unit.size - from)
            val part = unit.copyOfRange(from, from + len)
            // Her PARCA ayri sifreleniyor ve her birinin nonce'u ayri:
            // kare sirasi ile parca sirasi birlikte sayaci olusturuyor.
            val seq = frameSeq * 1024 + index
            val sealed = MediaCrypto.seal(part, k, sendDirection, seq) ?: continue
            val packet = ByteArray(9 + sealed.size)
            packet[0] = PACKET_TYPE
            packet[1] = (frameSeq ushr 24).toByte(); packet[2] = (frameSeq ushr 16).toByte()
            packet[3] = (frameSeq ushr 8).toByte();  packet[4] = frameSeq.toByte()
            packet[5] = (index ushr 8).toByte();     packet[6] = index.toByte()
            packet[7] = (count ushr 8).toByte();     packet[8] = count.toByte()
            System.arraycopy(sealed, 0, packet, 9, sealed.size)
            runCatching {
                socket.send(DatagramPacket(packet, packet.size,
                    InetAddress.getByName(to.first), to.second))
            }
        }
    }

    // MARK: - Alma ve birlestirme

    private class Pending(val count: Int) {
        val parts = arrayOfNulls<ByteArray>(count)
        var have = 0
        val at = System.currentTimeMillis()
    }

    private val assembly = LinkedHashMap<Long, Pending>()

    /**
     * Gelen goruntu parcasi.
     *
     * Eksik parcasi olan kare COZULEMEZ, o yuzden tam olmadan
     * verilmiyor. Yarim kalan kareler de birikmemeli: yenisi gelince
     * eskiler atiliyor, cunku gecikmis bir kareyi beklemek canli
     * goruntude anlamsiz.
     */
    fun ingest(packet: ByteArray, length: Int) {
        if (!running || length <= 9 || packet[0] != PACKET_TYPE) return
        val k = key ?: return
        val frame = ((packet[1].toLong() and 0xFF) shl 24) or
                    ((packet[2].toLong() and 0xFF) shl 16) or
                    ((packet[3].toLong() and 0xFF) shl 8) or
                    (packet[4].toLong() and 0xFF)
        val index = ((packet[5].toInt() and 0xFF) shl 8) or (packet[6].toInt() and 0xFF)
        val count = ((packet[7].toInt() and 0xFF) shl 8) or (packet[8].toInt() and 0xFF)
        if (count <= 0 || index >= count) return

        val dir: Byte = if (sendDirection == 3.toByte()) 4 else 3
        val seq = frame * 1024 + index
        val part = MediaCrypto.open(packet.copyOfRange(9, length), k, dir, seq) ?: return

        var complete: ByteArray? = null
        synchronized(assembly) {
            val p = assembly.getOrPut(frame) { Pending(count) }
            if (p.parts.size != count) return
            if (p.parts[index] == null) { p.parts[index] = part; p.have++ }
            if (p.have == count) {
                complete = p.parts.filterNotNull().reduce { a, b -> a + b }
                assembly.remove(frame)
            }
            // Yarim kalanlari temizle: eski kareyi beklemek canli
            // goruntude anlamsiz.
            val cutoff = System.currentTimeMillis() - 500
            assembly.entries.removeAll { it.value.at < cutoff || it.key < frame - 4 }
        }
        complete?.let { decodeAndDraw(it) }
    }

    /**
     * Tam kareyi cozup ekrana ciziyor.
     *
     * SPS/PPS ayri bir "codec config" biriminde geliyor ve cozucu
     * onlarsiz kurulamiyor. Bunu atlamak sessiz basarisizlik demek:
     * paketler geliyor, hicbir kare cikmiyor.
     */
    private fun decodeAndDraw(unit: ByteArray) {
        val surface = display ?: return
        if (!decoderReady) {
            if (!hasParameterSets(unit)) return          // anahtar kareyi bekle
            val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC,
                                                    WIDTH, HEIGHT)
            // csd-0 SPS/PPS'i tasiyor; bu olmadan cozucu kurulmuyor.
            fmt.setByteBuffer("csd-0", java.nio.ByteBuffer.wrap(unit))
            val d = runCatching {
                MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).also {
                    it.configure(fmt, surface, null, 0)
                    it.start()
                }
            }.getOrNull()
            if (d == null) { Log.w(TAG, "cozucu kurulamadi"); return }
            decoder = d
            decoderReady = true
            Log.i(TAG, "goruntu cozucusu kuruldu")
        }
        val d = decoder ?: return
        runCatching {
            val i = d.dequeueInputBuffer(10_000)
            if (i >= 0) {
                val buf = d.getInputBuffer(i) ?: return
                buf.clear(); buf.put(unit)
                d.queueInputBuffer(i, 0, unit.size, System.nanoTime() / 1000, 0)
            }
            val info = MediaCodec.BufferInfo()
            var o = d.dequeueOutputBuffer(info, 0)
            while (o >= 0) {
                d.releaseOutputBuffer(o, true)          // dogrudan yuzeye ciz
                o = d.dequeueOutputBuffer(info, 0)
            }
        }.onFailure { Log.w(TAG, "cozme hatasi: ${it.message}") }
    }

    private fun hasParameterSets(unit: ByteArray): Boolean {
        var i = 0
        while (i + 4 < unit.size) {
            if (unit[i].toInt() == 0 && unit[i + 1].toInt() == 0 &&
                unit[i + 2].toInt() == 0 && unit[i + 3].toInt() == 1) {
                val type = unit[i + 4].toInt() and 0x1F
                if (type == 7) return true              // SPS
                i += 4
            } else i++
        }
        return false
    }

    private fun releaseDecoder() {
        runCatching { decoder?.stop(); decoder?.release() }
        decoder = null
        decoderReady = false
    }

    // MARK: - Kamera

    private fun openCamera() {
        val surface = inputSurface ?: return
        val mgr = ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val id = runCatching {
            mgr.cameraIdList.firstOrNull {
                mgr.getCameraCharacteristics(it)
                    .get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_FRONT
            } ?: mgr.cameraIdList.firstOrNull()
        }.getOrNull() ?: return

        runCatching {
            @Suppress("MissingPermission")
            mgr.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) {
                    camera = device
                    runCatching {
                        val req = device.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
                        req.addTarget(surface)
                        req.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE,
                                android.util.Range(FPS, FPS))
                        @Suppress("DEPRECATION")
                        device.createCaptureSession(listOf(surface),
                            object : android.hardware.camera2.CameraCaptureSession.StateCallback() {
                                override fun onConfigured(
                                    s: android.hardware.camera2.CameraCaptureSession) {
                                    runCatching { s.setRepeatingRequest(req.build(), null, null) }
                                }
                                override fun onConfigureFailed(
                                    s: android.hardware.camera2.CameraCaptureSession) {
                                    Log.w(TAG, "kamera oturumu kurulamadi")
                                }
                            }, null)
                    }
                }
                override fun onDisconnected(device: CameraDevice) { device.close(); camera = null }
                override fun onError(device: CameraDevice, error: Int) {
                    Log.w(TAG, "kamera hatasi: $error"); device.close(); camera = null
                }
            }, null)
        }.onFailure { Log.w(TAG, "kamera acilamadi: ${it.message}") }
    }
}
