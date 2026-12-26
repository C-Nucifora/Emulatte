package org.local.emulatte.transitions

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import java.io.File

// The operator grants a real screen share. The service discards every buffer unread.
class Share : ComponentActivity() {
    private val prompt = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (it.resultCode == Activity.RESULT_OK && it.data != null) {
            startForegroundService(Intent(this, Projection::class.java).putExtra("grant", it.data))
        } else {
            File(filesDir, "projection").writeText("denied")
        }
        finish()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            File(filesDir, "projection").writeText("prompt")
            prompt.launch(getSystemService(MediaProjectionManager::class.java).createScreenCaptureIntent())
        }
    }
}

class Projection : Service() {
    private var projection: MediaProjection? = null
    private var displaySink: VirtualDisplay? = null
    private val handler = Handler(Looper.getMainLooper())
    private val sink = ImageReader.newInstance(128, 128, PixelFormat.RGBA_8888, 2)
    private val status by lazy { File(filesDir, "projection") }
    private val stop = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) { projection?.stop() }
    }

    override fun onBind(intent: Intent) = null

    override fun onCreate() {
        super.onCreate()
        registerReceiver(stop, IntentFilter("$packageName.STOP"), "android.permission.DUMP",
            null, Context.RECEIVER_EXPORTED)
    }

    override fun onStartCommand(intent: Intent, flags: Int, startId: Int): Int {
        val notifications = getSystemService(NotificationManager::class.java)
        notifications.createNotificationChannel(NotificationChannel(
            "share", "Mirror overlap", NotificationManager.IMPORTANCE_LOW))
        val notification = Notification.Builder(this, "share")
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentTitle("Redaction lab screen share").build()
        startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        val grant = requireNotNull(intent.getParcelableExtra("grant", Intent::class.java))
        val share = requireNotNull(getSystemService(MediaProjectionManager::class.java)
            .getMediaProjection(Activity.RESULT_OK, grant))
        projection = share
        share.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() { stopSelf() }
        }, handler)
        var first = true
        sink.setOnImageAvailableListener({ reader ->
            reader.acquireLatestImage()?.use {
                if (first) {
                    status.writeText("active")
                    first = false
                }
            }
        }, handler)
        displaySink = share.createVirtualDisplay("Overlap share", 128, 128, 160,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, sink.surface, null, handler)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        unregisterReceiver(stop)
        displaySink?.release()
        sink.close()
        projection?.stop()
        status.writeText("stopped")
        super.onDestroy()
    }
}
