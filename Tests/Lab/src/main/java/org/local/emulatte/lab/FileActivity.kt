package org.local.emulatte.lab

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.system.Os
import android.widget.TextView
import java.util.concurrent.Executors

/** The fixture only accepts the lab's synthetic document. No URI or file bytes leave the app. */
class FileActivity : Activity() {
    private val authority = "org.local.emulatte.guest.macfolder"
    private val worker = Executors.newSingleThreadExecutor()
    private var file: ParcelFileDescriptor? = null
    @Volatile private var status = "ready"
    private lateinit var run: String

    private val commands = object : BroadcastReceiver() {
        override fun onReceive(context: Context, request: Intent) {
            if (request.getStringExtra("run") != run) return
            when (request.getStringExtra("op")) {
                "post" -> post(request.getIntExtra("number", 1))
                "pick" -> {
                    status = "picking"
                    startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        putExtra(DocumentsContract.EXTRA_INITIAL_URI,
                            DocumentsContract.buildDocumentUri(authority, "test"))
                    }, 1)
                }
                "write" -> transfer(false)
                "retry" -> transfer(true)
                "close" -> finish()
            }
            resultData = status
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        run = intent.getStringExtra("run").orEmpty()
        if (Build.TYPE !in listOf("eng", "userdebug") || run.isEmpty()) {
            finish()
            return
        }
        setContentView(TextView(this).apply { text = "Emulatte lab file and notification test" })
        registerReceiver(commands, IntentFilter("$packageName.STEP"), RECEIVER_EXPORTED)
    }

    private fun post(number: Int) {
        val manager = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel("test", "Lab posts", NotificationManager.IMPORTANCE_DEFAULT)
        channel.lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        manager.createNotificationChannel(channel)
        manager.notify(number, Notification.Builder(this, channel.id)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("Emulatte lab")
            .setContentText("Synthetic notification $number").build())
    }

    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        val uri = data?.data
        if (result != RESULT_OK || uri != DocumentsContract.buildDocumentUri(authority, "data")) {
            status = "wrong-document"
            return
        }
        worker.execute {
            status = runCatching {
                val handle = requireNotNull(contentResolver.openFileDescriptor(uri, "rw"))
                file = handle
                val buffer = ByteArray(4)
                check(Os.pread(handle.fileDescriptor, buffer, 0, buffer.size, 0) == buffer.size)
                check(buffer.all { it == 0.toByte() })
                "open"
            }.getOrDefault("open-failed")
        }
    }

    private fun transfer(retry: Boolean) {
        status = "writing"
        worker.execute {
            val fd = requireNotNull(file).fileDescriptor
            val block = ByteArray(1 shl 20)
            if (retry) {
                // Use fresh ranges so an earlier read or a buffered write cannot satisfy this one.
                val read = runCatching { Os.pread(fd, block, 0, 4, 8L shl 20) }
                val write = runCatching { Os.pwrite(fd, block, 0, 4, 12L shl 20) }
                status = if (read.isFailure && write.isFailure) "blocked" else "access-after-lock"
            } else {
                val first = runCatching { Os.pwrite(fd, block, 0, block.size, 0) }
                status = if (first.isFailure || first.getOrThrow() < block.size) "short" else "written"
            }
        }
    }

    override fun onDestroy() {
        if (run.isNotEmpty() && Build.TYPE != "user") unregisterReceiver(commands)
        worker.execute { file?.close() }
        worker.shutdown()
        getSystemService(NotificationManager::class.java).cancelAll()
        super.onDestroy()
    }
}
