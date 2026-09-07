package dev.naer.andros

import android.app.Activity
import android.app.AlertDialog
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import dev.naer.andros.call.CallEngine
import dev.naer.andros.call.Hub

/**
 * Arama ekrani.
 *
 * KILIT EKRANININ USTUNDE aciliyor ve ekrani uyandiriyor: gelen arama
 * telefon cebindeyken de gorunmeli, yoksa "arama geldi ama gormedim"
 * olur. Bunun icin `setShowWhenLocked`/`setTurnScreenOn` var — eski
 * surumlerde ayni isi pencere bayraklari goruyor.
 */
class CallActivity : Activity() {

    private val engine by lazy { CallEngine.get(this) }
    private val hub by lazy { Hub.get(this) }

    private lateinit var avatar: TextView
    private lateinit var name: TextView
    private lateinit var stateText: TextView
    private lateinit var note: TextView
    private lateinit var buttons: LinearLayout
    private lateinit var accept: Button
    private lateinit var decline: Button
    private lateinit var quick: Button
    private lateinit var video: android.view.SurfaceView
    private lateinit var controls: LinearLayout
    private lateinit var micButton: Button
    private lateinit var speakerButton: Button
    private lateinit var cameraButton: Button

    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                            WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        setContentView(R.layout.activity_call)

        avatar = findViewById(R.id.callAvatar)
        name = findViewById(R.id.callName)
        stateText = findViewById(R.id.callState)
        note = findViewById(R.id.callNote)
        buttons = findViewById(R.id.callButtons)
        accept = findViewById(R.id.callAccept)
        decline = findViewById(R.id.callDecline)
        quick = findViewById(R.id.callQuick)
        controls = findViewById(R.id.callControls)
        video = findViewById(R.id.callVideo)
        // Yuzey HAZIR OLDUGUNDA cozucuye veriliyor: hazir olmadan
        // vermek `MediaCodec`'i gecersiz yuzeyle yapilandirmak olur.
        video.holder.addCallback(object : android.view.SurfaceHolder.Callback {
            override fun surfaceCreated(h: android.view.SurfaceHolder) {
                engine.setVideoSurface(h.surface)
            }
            override fun surfaceChanged(h: android.view.SurfaceHolder,
                                        f: Int, w: Int, ht: Int) {}
            override fun surfaceDestroyed(h: android.view.SurfaceHolder) {
                engine.setVideoSurface(null)
            }
        })
        micButton = findViewById(R.id.callMic)
        speakerButton = findViewById(R.id.callSpeaker)
        micButton.setOnClickListener {
            engine.setMicMuted(!engine.micMuted); refreshControls()
        }
        speakerButton.setOnClickListener {
            engine.setSpeakerMuted(!engine.speakerMuted); refreshControls()
        }
        cameraButton = findViewById(R.id.callCamera)
        cameraButton.setOnClickListener {
            engine.setCameraOff(!engine.cameraOff); refreshControls()
        }

        accept.setOnClickListener { engine.accept() }
        decline.setOnClickListener {
            if (engine.state is CallEngine.State.Ringing) engine.decline() else engine.hangUp()
        }
        quick.setOnClickListener { pickQuickReply() }

        engine.onState = { runOnUiThread { apply(it) } }
        apply(engine.state)
    }

    override fun onDestroy() {
        if (engine.onState != null) engine.onState = null
        super.onDestroy()
    }

    /// Geri tusuyla aramadan KACILMASIN: yanlislikla basinca arama
    /// arka planda kalirdi ve kapatmanin yolu gorunmezdi.
    @Deprecated("Deprecated in Java")
    override fun onBackPressed() { /* bilerek bos */ }

    private fun apply(s: CallEngine.State) {
        when (s) {
            is CallEngine.State.Idle -> finish()

            is CallEngine.State.Ringing -> {
                show(who(s.peer), if (s.video) "Görüntülü arama" else "Arıyor…")
                accept.visibility = View.VISIBLE
                decline.setText(R.string.decline)
                quick.visibility = View.VISIBLE
            }
            is CallEngine.State.Calling -> {
                show(who(s.peer), "Aranıyor…")
                accept.visibility = View.GONE
                decline.setText(R.string.hang_up)
                quick.visibility = View.GONE
            }
            is CallEngine.State.Connecting -> {
                show(who(s.peer), "Bağlanılıyor…")
                accept.visibility = View.GONE
                decline.setText(R.string.hang_up)
                quick.visibility = View.GONE
            }
            is CallEngine.State.Active -> {
                show(who(s.peer), "Görüşme sürüyor")
                if (s.video) { video.visibility = View.VISIBLE
                               cameraButton.visibility = View.VISIBLE }
                // GUVENLIK NUMARASI. Sunucu numara-kimlik eslemesinde
                // yalan soylerse araya girebilir; buna karsi tek gercek
                // savunma iki tarafin AYNI sayiyi gormesi.
                note.text = "Güvenlik numarası\n" +
                    dev.naer.andros.call.SafetyNumber.compute(hub.id, s.peer)
                note.setTextColor(getColor(R.color.text_dim))
                note.textSize = 12f
                note.visibility = View.VISIBLE
                accept.visibility = View.GONE
                decline.setText(R.string.hang_up)
                quick.visibility = View.GONE
                controls.visibility = View.VISIBLE
                refreshControls()
            }
            is CallEngine.State.Ended -> {
                stateText.text = when (s.reason) {
                    "declined" -> "Reddedildi"
                    "busy" -> "Meşgul"
                    "nopath" -> "Doğrudan bağlantı kurulamadı (ağ engelliyor)"
                    "failed" -> "Bağlanılamadı"
                    else -> "Arama bitti"
                }
                // Karsi tarafin biraktigi not BURADA gorunuyor: kapanma
                // ekrani birkac saniye duruyor ve okunacak yer orasi.
                note.text = s.note ?: ""
                note.visibility = if (s.note.isNullOrEmpty()) View.GONE else View.VISIBLE
                buttons.visibility = View.GONE
                quick.visibility = View.GONE
            }
        }
    }

    private fun show(whoText: String, state: String) {
        avatar.text = whoText.take(1).uppercase()
        name.text = whoText
        stateText.text = state
        note.visibility = View.GONE
        note.setTextColor(getColor(R.color.warn))
        note.textSize = 15f
        buttons.visibility = View.VISIBLE
        controls.visibility = View.GONE
    }

    private fun refreshControls() {
        micButton.setText(if (engine.micMuted) R.string.mic_off else R.string.mic_on)
        speakerButton.setText(if (engine.speakerMuted) R.string.sound_off
                              else R.string.sound_on)
        cameraButton.setText(if (engine.cameraOff) R.string.camera_off
                             else R.string.camera_on)
    }

    /// Ag KIMLIK konusuyor; kullaniciya 16 haneli dizi gostermek kimin
    /// aradigini soylemiyor. Once kimlige bagli numara araniyor.
    private fun who(peer: String): String = hub.store.number(peer) ?: peer

    private fun pickQuickReply() {
        val replies = CallEngine.quickReplies(this) + getString(R.string.own_note)
        AlertDialog.Builder(this)
            .setTitle(R.string.decline_with_note)
            .setItems(replies.toTypedArray()) { _, i ->
                if (i < replies.size - 1) { engine.decline(replies[i]); return@setItems }
                val field = EditText(this)
                val box = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setPadding(56, 24, 56, 8)
                    addView(field)
                }
                AlertDialog.Builder(this)
                    .setTitle(R.string.own_note)
                    .setMessage("Karşı tarafın arama ekranında görünür.")
                    .setView(box)
                    .setPositiveButton(R.string.decline) { _, _ ->
                        val t = field.text.toString().trim()
                        engine.decline(t.ifEmpty { null })
                        // Yazdigi metni listeye EKLE: ikinci kez
                        // yazmak zorunda kalmasin.
                        if (t.isNotEmpty()) CallEngine.addQuickReply(this, t)
                    }
                    .setNegativeButton(R.string.cancel, null)
                    .show()
            }
            .setNegativeButton(R.string.cancel, null)
            .show()
    }
}
