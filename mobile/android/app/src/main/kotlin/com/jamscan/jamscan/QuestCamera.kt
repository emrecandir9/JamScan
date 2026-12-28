package com.jamscan.jamscan

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.media.Image
import android.media.ImageReader
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.util.Size
import android.view.Surface
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.abs

/**
 * Meta Quest passthrough camera for the live scanner.
 *
 * Horizon OS exposes the headset's front RGB cameras only through Camera2
 * (not CameraX, which the `camera` plugin uses), so this opens one directly:
 * - the preview goes to a Flutter texture,
 * - YUV frames are streamed to Dart at most every `frameIntervalMs`,
 * - `takePicture` saves the next frame as a JPEG.
 * If the camera is lost after opening (disconnected or an error), an error
 * event goes to the frame stream.
 *
 * See https://developers.meta.com/horizon/documentation/native/android/pca-native-documentation
 */
class QuestCamera(
    private val activity: Activity,
    engine: FlutterEngine,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private val textures: TextureRegistry = engine.renderer
    private val methods = MethodChannel(engine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
    private val frames = EventChannel(engine.dartExecutor.binaryMessenger, FRAME_CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    private var permissionResult: MethodChannel.Result? = null

    @Volatile private var frameSink: EventChannel.EventSink? = null

    /** The open camera; main thread only. */
    private var run: CameraRun? = null

    init {
        methods.setMethodCallHandler(this)
        frames.setStreamHandler(this)
    }

    fun detach() {
        close()
        methods.setMethodCallHandler(null)
        frames.setStreamHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isQuest" -> result.success(isQuest())
            "requestPermission" -> requestPermission(result)
            "open" -> open(result, (call.argument<Number>("frameIntervalMs") ?: 200).toLong())
            "close" -> {
                close()
                result.success(null)
            }
            "takePicture" -> {
                val current = run
                if (current == null) result.success(null) else current.takePicture(result)
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        frameSink = events
    }

    override fun onCancel(arguments: Any?) {
        frameSink = null
    }

    // Quest headsets report "Oculus" as the manufacturer; newer firmware may
    // say "Meta".
    private fun isQuest(): Boolean {
        val maker = Build.MANUFACTURER.lowercase()
        return maker == "oculus" || maker == "meta"
    }

    // --- Permissions ---------------------------------------------------

    // Meta's pages disagree on whether CAMERA, HEADSET_CAMERA or both are
    // needed. Ask for whichever is missing, and report "granted" when at
    // least one is; if the camera then refuses, opening fails with
    // accessDenied and the next request asks for the missing one again.
    private fun requestPermission(result: MethodChannel.Result) {
        val missing = PERMISSIONS.filter { !isGranted(it) }
        if (missing.isEmpty()) {
            result.success("granted")
            return
        }
        if (permissionResult != null) {
            result.error("busy", "A permission request is already open", null)
            return
        }
        permissionResult = result
        activity.requestPermissions(missing.toTypedArray(), PERMISSION_REQUEST)
    }

    /** Called by [MainActivity.onRequestPermissionsResult]. */
    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val result = permissionResult ?: return true
        permissionResult = null
        result.success(
            when {
                PERMISSIONS.any { isGranted(it) } -> "granted"
                // The dialog was interrupted (for example the headset was
                // taken off): not a refusal.
                grantResults.isEmpty() -> "denied"
                // No rationale right after a refusal means "Don't ask again".
                permissions.none { activity.shouldShowRequestPermissionRationale(it) } ->
                    "permanentlyDenied"
                else -> "denied"
            },
        )
        return true
    }

    private fun isGranted(permission: String) =
        activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    // --- Opening and closing -------------------------------------------

    private fun open(result: MethodChannel.Result, frameIntervalMs: Long) {
        close()
        val manager = activity.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        try {
            val cameraId = pickCamera(manager)
                ?: return result.error("unavailable", "No passthrough camera found", null)
            val size = pickSize(manager, cameraId)
                ?: return result.error("unavailable", "Camera has no YUV output", null)
            val orientation = manager.getCameraCharacteristics(cameraId)
                .get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0
            Log.i(TAG, "Opening camera $cameraId at ${size.width}x${size.height}, sensor orientation $orientation")
            run = CameraRun(cameraId, size, orientation, frameIntervalMs, result).also { it.start(manager) }
        } catch (e: CameraAccessException) {
            close()
            result.error("unavailable", e.message, null)
        }
    }

    private fun close() {
        run?.shutdown()
        run = null
    }

    /**
     * One opened camera. Camera2 objects are only touched on its own
     * thread; [shutdown] tears them down there before releasing the
     * texture, so no callback runs against closed objects.
     */
    private inner class CameraRun(
        private val cameraId: String,
        private val size: Size,
        private val sensorOrientation: Int,
        private val frameIntervalMs: Long,
        result: MethodChannel.Result,
    ) {
        private val thread = HandlerThread("QuestCamera").apply { start() }
        private val handler = Handler(thread.looper)
        private val producer = textures.createSurfaceProducer().apply { setSize(size.width, size.height) }
        private val reader = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 3)

        /** The Dart `open` call until it is answered; main thread only. */
        private var pending: MethodChannel.Result? = result

        @Volatile var closed = false
            private set

        // Camera thread only.
        private var device: CameraDevice? = null
        private var session: CameraCaptureSession? = null
        private var previewSurface: Surface? = null
        private var lastFrameAt = 0L

        private val pictures = mutableListOf<MethodChannel.Result>()

        @SuppressLint("MissingPermission") // Dart asks for permission first.
        fun start(manager: CameraManager) {
            val surface = producer.surface // Flutter wants this on the main thread.
            handler.post { previewSurface = surface }
            producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                // Flutter may destroy and recreate the preview surface (for
                // example while the app is in the background).
                override fun onSurfaceAvailable() {
                    if (closed) return
                    val fresh = producer.surface
                    handler.post {
                        previewSurface = fresh
                        startSession()
                    }
                }

                override fun onSurfaceCleanup() {
                    // The surface goes away when this returns, so stop
                    // drawing into it first.
                    onCameraThread {
                        previewSurface = null
                        stopSession()
                    }
                }
            })
            reader.setOnImageAvailableListener({ onImage() }, handler)
            try {
                manager.openCamera(cameraId, deviceCallback, handler)
            } catch (e: SecurityException) {
                failed("accessDenied", e.message)
            } catch (e: CameraAccessException) {
                failed("unavailable", e.message)
            } catch (e: IllegalArgumentException) {
                failed("unavailable", e.message)
            }
        }

        private val deviceCallback = object : CameraDevice.StateCallback() {
            override fun onOpened(camera: CameraDevice) {
                if (closed) {
                    camera.close()
                    return
                }
                device = camera
                startSession()
            }

            override fun onDisconnected(camera: CameraDevice) {
                camera.close()
                device = null
                failed("unavailable", "Camera disconnected")
            }

            override fun onError(camera: CameraDevice, error: Int) {
                camera.close()
                device = null
                failed("unavailable", "Camera error $error")
            }
        }

        /** Camera thread. Starts streaming once both the camera and the surface exist. */
        @Suppress("DEPRECATION") // createCaptureSession(List) works on every API level we run on.
        private fun startSession() {
            if (closed) return
            val camera = device ?: return
            val surface = previewSurface ?: return
            stopSession()
            try {
                camera.createCaptureSession(
                    listOf(surface, reader.surface),
                    object : CameraCaptureSession.StateCallback() {
                        override fun onConfigured(configured: CameraCaptureSession) {
                            if (closed || device !== camera || previewSurface !== surface) {
                                configured.close()
                                return
                            }
                            session = configured
                            try {
                                val request = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                                    addTarget(surface)
                                    addTarget(reader.surface)
                                }.build()
                                configured.setRepeatingRequest(request, null, handler)
                                main.post { answer { it.success(info()) } }
                            } catch (e: Exception) {
                                failed("unavailable", e.message)
                            }
                        }

                        override fun onConfigureFailed(rejected: CameraCaptureSession) {
                            if (closed || previewSurface !== surface) return
                            failed("unavailable", "Capture session failed")
                        }
                    },
                    handler,
                )
            } catch (e: Exception) {
                failed("unavailable", e.message)
            }
        }

        /** Camera thread. */
        private fun stopSession() {
            try {
                session?.close()
            } catch (e: Exception) {
                // Already closed.
            }
            session = null
            finishPictures(null)
        }

        private fun info() = mapOf(
            "textureId" to producer.id(),
            "width" to size.width,
            "height" to size.height,
            "cameraId" to cameraId,
            "sensorOrientation" to sensorOrientation,
        )

        /** Main thread. Answers the Dart `open` call if it is still waiting. */
        private fun answer(reply: (MethodChannel.Result) -> Unit) {
            val waiting = pending ?: return
            pending = null
            reply(waiting)
        }

        /** Any thread. Reports the failure to Dart and closes this camera. */
        private fun failed(code: String, message: String?) {
            Log.w(TAG, "Camera failed: $code $message")
            main.post {
                if (closed) return@post
                val waiting = pending
                pending = null
                if (waiting != null) {
                    waiting.error(code, message, null)
                } else {
                    frameSink?.error(code, message, null)
                }
                if (run === this@CameraRun) close() else shutdown()
            }
        }

        /** Main thread. */
        fun shutdown() {
            if (closed) return
            closed = true
            answer { it.error("unavailable", "Camera closed", null) }
            onCameraThread {
                stopSession()
                device?.close()
                device = null
                reader.setOnImageAvailableListener(null, null)
                reader.close()
            }
            thread.quitSafely()
            producer.release()
            finishPictures(null)
        }

        /** Runs [block] on the camera thread and waits (briefly) for it. */
        private fun onCameraThread(block: () -> Unit) {
            val done = CountDownLatch(1)
            val posted = handler.post {
                try {
                    block()
                } finally {
                    done.countDown()
                }
            }
            if (posted) done.await(1, TimeUnit.SECONDS)
        }

        // --- Frames ----------------------------------------------------

        /** Camera thread. */
        private fun onImage() {
            if (closed) return
            val image = try {
                reader.acquireLatestImage()
            } catch (e: IllegalStateException) {
                null
            } ?: return
            try {
                val hasPictures = synchronized(pictures) { pictures.isNotEmpty() }
                if (hasPictures) finishPictures(saveJpeg(image))
                val now = SystemClock.elapsedRealtime()
                if (frameSink != null && now - lastFrameAt >= frameIntervalMs) {
                    lastFrameAt = now
                    val frame = copyFrame(image)
                    main.post { frameSink?.success(frame) }
                }
            } catch (e: IllegalStateException) {
                // The reader closed under us; the run is shutting down.
            } finally {
                image.close()
            }
        }

        // --- Still pictures --------------------------------------------

        /** Main thread. Answered with the next frame, or null if streaming stops. */
        fun takePicture(result: MethodChannel.Result) {
            if (closed) {
                result.success(null)
                return
            }
            synchronized(pictures) { pictures.add(result) }
            handler.post { if (session == null) finishPictures(null) }
        }

        private fun finishPictures(path: String?) {
            val waiting = synchronized(pictures) {
                pictures.toList().also { pictures.clear() }
            }
            if (waiting.isNotEmpty()) main.post { waiting.forEach { it.success(path) } }
        }

        private fun saveJpeg(image: Image): String? = try {
            val file = File.createTempFile("quest_capture_", ".jpg", activity.cacheDir)
            FileOutputStream(file).use { out ->
                YuvImage(toNv21(image), ImageFormat.NV21, image.width, image.height, null)
                    .compressToJpeg(Rect(0, 0, image.width, image.height), 92, out)
            }
            file.absolutePath
        } catch (e: Exception) {
            Log.w(TAG, "Saving picture failed", e)
            null
        }
    }

    // --- Image helpers -------------------------------------------------

    // Same layout as the `camera` plugin's CameraImage, so Dart builds the
    // same CameraFrame from it.
    private fun copyFrame(image: Image): Map<String, Any> {
        val (y, u, v) = image.planes
        return mapOf(
            "width" to image.width,
            "height" to image.height,
            "y" to y.buffer.toBytes(),
            "u" to u.buffer.toBytes(),
            "v" to v.buffer.toBytes(),
            "yRowStride" to y.rowStride,
            "uvRowStride" to u.rowStride,
            "uvPixelStride" to u.pixelStride,
        )
    }

    private fun ByteBuffer.toBytes(): ByteArray {
        val copy = duplicate()
        copy.rewind()
        return ByteArray(copy.remaining()).also { copy.get(it) }
    }

    private fun toNv21(image: Image): ByteArray {
        val width = image.width
        val height = image.height
        val (yPlane, uPlane, vPlane) = image.planes
        val out = ByteArray(width * height + 2 * (width / 2) * (height / 2))

        val y = yPlane.buffer.duplicate()
        for (row in 0 until height) {
            y.position(row * yPlane.rowStride)
            y.get(out, row * width, width)
        }

        val u = uPlane.buffer
        val v = vPlane.buffer
        var offset = width * height
        for (row in 0 until height / 2) {
            for (col in 0 until width / 2) {
                out[offset++] = v.get(row * vPlane.rowStride + col * vPlane.pixelStride)
                out[offset++] = u.get(row * uPlane.rowStride + col * uPlane.pixelStride)
            }
        }
        return out
    }

    // --- Camera selection ----------------------------------------------

    /**
     * The passthrough camera, preferring the left one. Meta marks them with
     * vendor tags; other devices fall back to the first back camera.
     */
    private fun pickCamera(manager: CameraManager): String? {
        val ids = manager.cameraIdList
        val passthrough = ids.mapNotNull { id ->
            val characteristics = manager.getCameraCharacteristics(id)
            val source = metaTag(characteristics, KEY_CAMERA_SOURCE)
            val position = metaTag(characteristics, KEY_CAMERA_POSITION)
            Log.i(TAG, "Camera $id: source=$source position=$position")
            if (source == CAMERA_SOURCE_PASSTHROUGH) id to position else null
        }
        if (passthrough.isNotEmpty()) {
            return (passthrough.firstOrNull { it.second == POSITION_LEFT } ?: passthrough.first()).first
        }
        return ids.firstOrNull {
            manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) ==
                CameraCharacteristics.LENS_FACING_BACK
        } ?: ids.firstOrNull()
    }

    private fun metaTag(characteristics: CameraCharacteristics, name: String): Int? {
        // Custom keys need API 29; every Quest that has the passthrough API
        // runs a newer Android.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        return try {
            characteristics.get(CameraCharacteristics.Key(name, Int::class.java))
        } catch (e: Exception) {
            null
        }
    }

    /** 1280x960 when offered (the original passthrough size), else the closest 4:3 size. */
    private fun pickSize(manager: CameraManager, cameraId: String): Size? {
        val map = manager.getCameraCharacteristics(cameraId)
            .get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return null
        val sizes = map.getOutputSizes(ImageFormat.YUV_420_888)?.toList().orEmpty()
        Log.i(TAG, "YUV sizes: ${sizes.joinToString()}")
        if (sizes.isEmpty()) return null
        sizes.firstOrNull { it.width == 1280 && it.height == 960 }?.let { return it }
        val fourByThree = sizes.filter { it.width * 3 == it.height * 4 }
        return (fourByThree.ifEmpty { sizes }).minByOrNull { abs(it.width - 1280) }
    }

    companion object {
        private const val TAG = "QuestCamera"
        private const val METHOD_CHANNEL = "jamscan/quest_camera"
        private const val FRAME_CHANNEL = "jamscan/quest_camera/frames"
        private const val PERMISSION_REQUEST = 4310
        private const val HEADSET_CAMERA = "horizonos.permission.HEADSET_CAMERA"
        private val PERMISSIONS = arrayOf(Manifest.permission.CAMERA, HEADSET_CAMERA)

        private const val KEY_CAMERA_SOURCE = "com.meta.extra_metadata.camera_source"
        private const val KEY_CAMERA_POSITION = "com.meta.extra_metadata.position"
        private const val CAMERA_SOURCE_PASSTHROUGH = 0
        private const val POSITION_LEFT = 0
    }
}
