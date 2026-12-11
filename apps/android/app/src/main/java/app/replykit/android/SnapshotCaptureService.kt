package app.replykit.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.view.WindowManager
import java.util.UUID

class SnapshotCaptureService : Service() {
    private class Capture(val id: UUID, val gate: SnapshotGate) {
        var projection: MediaProjection? = null
        var callback: MediaProjection.Callback? = null
        var reader: ImageReader? = null
        var display: VirtualDisplay? = null
        var visible = true
    }

    private val handler = Handler(Looper.getMainLooper())
    private var current: Capture? = null
    private val timeout = Runnable { finish() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            finish()
            return START_NOT_STICKY
        }
        val id = intent?.getStringExtra(ID)?.let { runCatching { UUID.fromString(it) }.getOrNull() }
        val grant = intent?.let(::projectionGrant)
        if (id == null || grant == null || !SnapshotWorkspace.isWaiting(id)) {
            if (current == null) stopSelf()
            return START_NOT_STICKY
        }
        releaseCurrent()
        val now = SystemClock.elapsedRealtime()
        val capture = Capture(id, SnapshotGate(now + 650, now + DURATION_MS))
        current = capture
        try {
            startForeground(40, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            val projection = getSystemService(MediaProjectionManager::class.java)
                .getMediaProjection(android.app.Activity.RESULT_OK, grant) ?: error("Projection unavailable")
            capture.projection = projection
            val callback = object : MediaProjection.Callback() {
                override fun onStop() {
                    if (current === capture) finish()
                }

                override fun onCapturedContentVisibilityChanged(isVisible: Boolean) {
                    capture.visible = isVisible
                }
            }
            capture.callback = callback
            projection.registerCallback(callback, handler)

            val metrics = resources.displayMetrics
            val bounds = if (Build.VERSION.SDK_INT >= 30) getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds else null
            val nativeWidth = bounds?.width() ?: metrics.widthPixels
            val nativeHeight = bounds?.height() ?: metrics.heightPixels
            val scale = minOf(1.0, 1440.0 / maxOf(nativeWidth, nativeHeight))
            val width = (nativeWidth * scale).toInt().coerceAtLeast(1)
            val height = (nativeHeight * scale).toInt().coerceAtLeast(1)
            val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
            capture.reader = reader
            reader.setOnImageAvailableListener({ readFrame(capture, it) }, handler)
            capture.display = projection.createVirtualDisplay(
                "ReplyKit snapshot", width, height, (metrics.densityDpi * scale).toInt().coerceAtLeast(1),
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, reader.surface, null, handler
            )
            handler.postDelayed(timeout, DURATION_MS)
        } catch (_: RuntimeException) {
            finish()
        }
        return START_NOT_STICKY
    }

    private fun readFrame(capture: Capture, reader: ImageReader) {
        if (current !== capture) return
        if (!SnapshotWorkspace.isWaiting(capture.id)) {
            finish()
            return
        }
        val bitmap = try {
            reader.acquireLatestImage()?.use { image ->
                if (!capture.visible || !capture.gate.claimFrame(SystemClock.elapsedRealtime())) return
                val plane = image.planes.first()
                val pixels = FrameRows.pack(plane.buffer, image.width, image.height, plane.rowStride, plane.pixelStride)
                    ?: error("Invalid capture frame")
                Bitmap.createBitmap(image.width, image.height, Bitmap.Config.ARGB_8888).apply {
                    copyPixelsFromBuffer(pixels)
                }
            } ?: return
        } catch (_: RuntimeException) {
            finish()
            return
        }
        finish(bitmap.takeUnless { isBlank(it) })
    }

    private fun isBlank(bitmap: Bitmap): Boolean {
        val first = bitmap.getPixel(bitmap.width / 2, bitmap.height / 2)
        return (1..8).all { x ->
            (1..8).all { y -> bitmap.getPixel(bitmap.width * x / 9, bitmap.height * y / 9) == first }
        }
    }

    private fun finish(image: Bitmap? = null) {
        val capture = current
        releaseCurrent()
        if (capture != null) {
            if (image == null) SnapshotWorkspace.failure(capture.id, R.string.capture_unavailable)
            else SnapshotWorkspace.preview(capture.id, image)
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun releaseCurrent() {
        handler.removeCallbacks(timeout)
        val capture = current ?: return
        current = null
        capture.gate.revoke()
        capture.reader?.setOnImageAvailableListener(null, null)
        capture.display?.release()
        capture.reader?.close()
        capture.callback?.let { capture.projection?.unregisterCallback(it) }
        capture.projection?.stop()
    }

    override fun onDestroy() {
        current?.let { SnapshotWorkspace.failure(it.id, R.string.capture_unavailable) }
        releaseCurrent()
        super.onDestroy()
    }

    private fun notification(): Notification {
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, getString(R.string.capture_channel), NotificationManager.IMPORTANCE_LOW)
        )
        val stop = PendingIntent.getService(
            this, 0, Intent(this, SnapshotCaptureService::class.java).setAction(STOP),
            PendingIntent.FLAG_IMMUTABLE
        )
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentTitle(getString(R.string.capture_notification))
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, getString(R.string.stop_capture), stop).build())
            .build()
    }

    @Suppress("DEPRECATION")
    private fun projectionGrant(intent: Intent): Intent? = if (Build.VERSION.SDK_INT >= 33) {
        intent.getParcelableExtra(GRANT, Intent::class.java)
    } else intent.getParcelableExtra(GRANT)

    companion object {
        private const val CHANNEL = "replykit_capture"
        private const val STOP = "app.replykit.android.STOP_SNAPSHOT"
        private const val ID = "capture_id"
        private const val GRANT = "projection_grant"
        private const val DURATION_MS = 8_000L

        internal fun start(context: Context, id: UUID, grant: Intent) {
            context.startForegroundService(Intent(context, SnapshotCaptureService::class.java)
                .putExtra(ID, id.toString()).putExtra(GRANT, grant))
        }

        internal fun stop(context: Context) {
            context.stopService(Intent(context, SnapshotCaptureService::class.java))
        }
    }
}
