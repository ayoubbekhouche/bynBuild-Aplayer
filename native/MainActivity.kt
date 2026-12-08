package com.aplayer.aplayer

import android.Manifest
import android.content.ContentUris
import android.content.Intent
import android.app.DownloadManager
import android.content.Context
import android.os.Environment
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import android.util.Size
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import java.io.File
import java.io.FileOutputStream

class MainActivity : AudioServiceActivity() {
    private var pending: MethodChannel.Result? = null
    private var shareSink: EventChannel.EventSink? = null
    private var pendingSharedText: String? = null

    private fun sharedText(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_SEND) return null
        return intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()?.takeIf { it.isNotEmpty() }
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        pendingSharedText = sharedText(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        sharedText(intent)?.let { text ->
            if (shareSink != null) shareSink?.success(text) else pendingSharedText = text
        }
    }

    private fun perms(): Array<String> =
        if (Build.VERSION.SDK_INT >= 33)
            arrayOf(Manifest.permission.READ_MEDIA_AUDIO, Manifest.permission.POST_NOTIFICATIONS)
        else arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)

    private fun granted(): Boolean =
        if (Build.VERSION.SDK_INT >= 23)
            checkSelfPermission(perms()[0]) == PackageManager.PERMISSION_GRANTED
        else true

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 77) {
            pending?.success(granted())
            pending = null
        }
    }

    private fun querySongs(): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val proj = arrayOf(
            MediaStore.Audio.Media._ID, MediaStore.Audio.Media.TITLE,
            MediaStore.Audio.Media.ARTIST, MediaStore.Audio.Media.ALBUM,
            MediaStore.Audio.Media.ALBUM_ID, MediaStore.Audio.Media.DURATION,
            MediaStore.Audio.Media.DATE_ADDED
        )
        val sel = "${MediaStore.Audio.Media.IS_MUSIC} != 0 AND ${MediaStore.Audio.Media.DURATION} >= 10000"
        contentResolver.query(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, proj, sel, null, null)?.use { c ->
            while (c.moveToNext()) {
                out.add(
                    mapOf(
                        "id" to c.getLong(0), "title" to c.getString(1), "artist" to c.getString(2),
                        "album" to c.getString(3), "albumId" to c.getLong(4), "duration" to c.getLong(5),
                        "date" to c.getLong(6)
                    )
                )
            }
        }
        return out
    }

    // صورة كل أغنية على حدة (من داخل ملفها) وتُحفظ كملف مؤقت لاستخدامها في التطبيق والإشعار
    private fun artFile(id: Long): String? {
        val dir = File(cacheDir, "art")
        dir.mkdirs()
        val f = File(dir, "$id.jpg")
        if (f.exists() && f.length() > 0) return f.absolutePath
        val uri = ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
        var bmp: Bitmap? = null
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(this, uri)
            val bytes = r.embeddedPicture
            if (bytes != null) {
                val o = BitmapFactory.Options()
                o.inJustDecodeBounds = true
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, o)
                var s = 1
                while (o.outWidth / (s * 2) >= 600 && o.outHeight / (s * 2) >= 600) s *= 2
                val o2 = BitmapFactory.Options()
                o2.inSampleSize = s
                bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, o2)
            }
        } catch (e: Exception) {
        } finally {
            try { r.release() } catch (e: Exception) {}
        }
        if (bmp == null && Build.VERSION.SDK_INT >= 29) {
            try { bmp = contentResolver.loadThumbnail(uri, Size(512, 512), null) } catch (e: Exception) {}
        }
        val b = bmp ?: return null
        return try {
            FileOutputStream(f).use { b.compress(Bitmap.CompressFormat.JPEG, 88, it) }
            f.absolutePath
        } catch (e: Exception) {
            null
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "aplayer/share").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                shareSink = events
                pendingSharedText?.let { events?.success(it); pendingSharedText = null }
            }
            override fun onCancel(arguments: Any?) { shareSink = null }
        })
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aplayer/media").setMethodCallHandler { call, result ->
            when (call.method) {
                "downloadMp3" -> {
                    try {
                        val url = call.argument<String>("url") ?: throw IllegalArgumentException("رابط غير صالح")
                        val uri = Uri.parse(url)
                        val name = (uri.lastPathSegment ?: "audio.mp3").replace(Regex("[^A-Za-z0-9._-]"), "_").take(100)
                        val request = DownloadManager.Request(uri)
                            .setTitle(name)
                            .setDescription("Aplayer")
                            .setMimeType("audio/mpeg")
                            .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                            .setDestinationInExternalPublicDir(Environment.DIRECTORY_MUSIC, "Aplayer/$name")
                        val manager = getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
                        manager.enqueue(request)
                        result.success("بدأ تنزيل الملف إلى Music/Aplayer")
                    } catch (e: Exception) {
                        result.error("DOWNLOAD_ERROR", e.message ?: "تعذر بدء التنزيل", null)
                    }
                }
                "check" -> result.success(granted())
                "request" -> {
                    if (granted()) result.success(true)
                    else {
                        pending = result
                        requestPermissions(perms(), 77)
                    }
                }
                "settings" -> {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
                    result.success(true)
                }
                "songs" -> Thread {
                    try {
                        val l = querySongs()
                        runOnUiThread { result.success(l) }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("ERR", e.message, null) }
                    }
                }.start()
                "art" -> {
                    val id = call.argument<Number>("id")?.toLong() ?: 0L
                    Thread {
                        val p = artFile(id)
                        runOnUiThread { result.success(p) }
                    }.start()
                }
                "getVolume" -> {
                    val am = getSystemService(AUDIO_SERVICE) as AudioManager
                    val mx = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                    result.success(if (mx > 0) am.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / mx else 0.0)
                }
                "setVolume" -> {
                    try {
                        val am = getSystemService(AUDIO_SERVICE) as AudioManager
                        val mx = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                        val v = call.argument<Double>("v") ?: 0.0
                        am.setStreamVolume(AudioManager.STREAM_MUSIC, Math.round(v * mx).toInt(), 0)
                    } catch (e: Exception) {}
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }
}
