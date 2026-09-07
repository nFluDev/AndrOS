package dev.naer.andros

import android.app.Activity
import android.app.AlertDialog
import android.app.DownloadManager
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.util.Log

/**
 * Guncelleme indirici.
 *
 * KURAN BIZ DEGILIZ. Onceki surumde APK'yi kendimiz indirip kurulum
 * ekranini biz aciyorduk; bunun icin `REQUEST_INSTALL_PACKAGES` izni
 * gerekiyordu ve o izin, Play Protect'in "zararli olabilir" kararina
 * katkida bulunan sinyallerden biriydi. Artik indirmeyi SISTEMIN
 * indirme yoneticisine birakiyoruz: APK'yi o indiriyor, bildirime
 * dokununca kurulum ekranini o aciyor. Bu izne ihtiyacimiz kalmiyor.
 *
 * Bedeli acikca soylenmeli: kullanici bir kez daha dokunuyor.
 * Kazanci, uygulamanin "baska uygulama kurabilir" yetkisini hic
 * istememesi.
 *
 * Sessiz kurulum YOK — Android buna izin vermiyor, vermeli de degil.
 */
object Installer {

    private const val TAG = "AndrOS.Installer"

    fun downloadAndInstall(activity: Activity, url: String, version: String) {
        val name = "AndrOS-$version.apk"
        val request = DownloadManager.Request(Uri.parse(url)).apply {
            setTitle("AndrOS $version")
            setDescription("Güncelleme indiriliyor")
            setMimeType("application/vnd.android.package-archive")
            // Indirilenler klasoru: kullanici dosyayi bulabilsin ve
            // bildirim kaybolursa oradan kurabilsin.
            setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, name)
            setNotificationVisibility(
                DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
            setAllowedOverMetered(true)
        }
        val ok = runCatching {
            val dm = activity.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
            dm.enqueue(request)
        }.onFailure { Log.w(TAG, "indirme baslatilamadi: ${it.message}") }.isSuccess

        AlertDialog.Builder(activity)
            .setTitle(if (ok) "İndiriliyor" else "İndirilemedi")
            .setMessage(if (ok)
                "AndrOS $version indiriliyor. Bittiğinde bildirime dokun; " +
                "kurulum ekranı açılır.\n\nBildirim kaybolursa dosya " +
                "İndirilenler klasöründe: $name"
            else
                "İndirme başlatılamadı. Tarayıcıdan indirip İndirilenler " +
                "klasöründen kurabilirsin.")
            .setPositiveButton("Tamam", null)
            .apply {
                if (ok) setNeutralButton("İndirilenler") { _, _ ->
                    runCatching {
                        activity.startActivity(
                            android.content.Intent(DownloadManager.ACTION_VIEW_DOWNLOADS))
                    }
                }
            }
            .show()
    }
}
