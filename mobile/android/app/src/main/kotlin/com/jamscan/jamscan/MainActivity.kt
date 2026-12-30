package com.jamscan.jamscan

import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var streaming: MethodChannel? = null
    private val videoExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var questCamera: QuestCamera? = null

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        questCamera?.detach()
        questCamera = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (questCamera?.onRequestPermissionsResult(requestCode, permissions, grantResults) != true) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        streaming = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jamscan/streaming")
        streaming?.setMethodCallHandler { call, result ->
            if (call.method != "open") {
                result.notImplemented()
            } else {
                val uri = Uri.parse(call.arguments as? String ?: "")
                val hosts = setOf("music.apple.com", "open.spotify.com", "accounts.spotify.com")
                if (uri.scheme != "https" || uri.authority !in hosts) {
                    result.success(false)
                } else {
                    result.success(runCatching {
                        startActivity(Intent(Intent.ACTION_VIEW, uri))
                        true
                    }.getOrDefault(false))
                }
            }
        }
        // Meta Quest passthrough camera for the live scanner (QuestCamera.kt).
        questCamera = QuestCamera(this, flutterEngine)
        // Video import: exact frames from a video file, and keeping the
        // screen awake (see lib/services/video_frames.dart).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jamscan/video")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "duration" -> {
                        val path = call.argument<String>("path")
                        videoExecutor.execute {
                            val ms = path?.let { videoDuration(it) }
                            mainHandler.post { result.success(ms) }
                        }
                    }
                    "frameAt" -> {
                        val path = call.argument<String>("path")
                        val ms = call.argument<Int>("ms")
                        val maxSide = call.argument<Int>("maxSide")
                        videoExecutor.execute {
                            val bytes = if (path == null || ms == null || maxSide == null) {
                                null
                            } else {
                                videoFrame(path, ms, maxSide)
                            }
                            mainHandler.post { result.success(bytes) }
                        }
                    }
                    "keepAwake" -> {
                        if (call.argument<Boolean>("on") == true) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val uri = intent.data ?: return
        if (uri.scheme == "com.jamscan.spotify" && uri.host == "callback") {
            streaming?.invokeMethod("spotifyCallback", uri.toString())
        }
    }

    private fun videoDuration(path: String): Int? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            if (retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) != "yes") {
                null
            } else {
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toIntOrNull()
                    ?.takeIf { it > 0 }
            }
        } catch (e: Exception) {
            null
        } finally {
            retriever.release()
        }
    }

    private fun videoFrame(path: String, ms: Int, maxSide: Int): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            val us = ms * 1000L
            // The retriever turns frames upright (by the track rotation) and
            // keeps their aspect, so square bounds cap the longer side
            // whichever way the video is turned.
            val bitmap: Bitmap = if (Build.VERSION.SDK_INT >= 27) {
                retriever.getScaledFrameAtTime(
                    us, MediaMetadataRetriever.OPTION_CLOSEST, maxSide, maxSide,
                )
            } else {
                retriever.getFrameAtTime(us, MediaMetadataRetriever.OPTION_CLOSEST)
                    ?.let { scaleToFit(it, maxSide) }
            } ?: return null
            val out = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)
            out.toByteArray()
        } catch (e: Exception) {
            null
        } finally {
            retriever.release()
        }
    }

    private fun scaleToFit(bitmap: Bitmap, maxSide: Int): Bitmap {
        val scale = minOf(1.0, maxSide.toDouble() / maxOf(bitmap.width, bitmap.height))
        if (scale >= 1.0) return bitmap
        return Bitmap.createScaledBitmap(
            bitmap,
            maxOf(1, (bitmap.width * scale).toInt()),
            maxOf(1, (bitmap.height * scale).toInt()),
            true,
        )
    }
}
