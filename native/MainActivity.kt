package com.aplayer.aplayer

import android.Manifest
import android.content.ContentUris
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import android.util.Size
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream

class MainActivity : AudioServiceActivity() {
    private var pending: MethodChannel.Result? = null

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
                        "album" to c.getString(3), "albumId" to c.getLong(4), "duration" to c.getLong(5), "date" to c.getLong(6)
                    )
                )
            }
        }
        return out
    }

    private fun art(id: Long, aid: Long): ByteArray? = try {
        if (Build.VERSION.SDK_INT >= 29) {
            val u = ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
            val bmp = contentResolver.loadThumbnail(u, Size(400, 400), null)
            val s = ByteArrayOutputStream()
            bmp.compress(android.graphics.Bitmap.CompressFormat.JPEG, 85, s)
            s.toByteArray()
        } else {
            contentResolver.openInputStream(Uri.parse("content://media/external/audio/albumart/$aid"))?.use { it.readBytes() }
        }
    } catch (e: Exception) {
        null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aplayer/media").setMethodCallHandler { call, result ->
            when (call.method) {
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
                    val aid = call.argument<Number>("aid")?.toLong() ?: 0L
                    Thread {
                        val b = art(id, aid)
                        runOnUiThread { result.success(b) }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }
}
