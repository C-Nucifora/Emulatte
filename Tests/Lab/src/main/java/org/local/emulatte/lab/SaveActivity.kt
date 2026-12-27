package org.local.emulatte.lab

import android.app.Activity
import android.app.KeyguardManager
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.net.Uri
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.os.IBinder
import android.os.OperationCanceledException
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.DocumentsContract
import android.system.ErrnoException
import android.system.Os
import android.util.Log
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import java.io.FileNotFoundException
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

private const val AUTHORITY = "org.local.emulatte.guest.macfolder"
private const val HALF = "half of"
private val MODES = listOf("w", "wt", "rwt")

/** Saves files in a shared Mac folder. Tests/Lab/folder-saves.md has the steps and the files. */
class SaveActivity : Activity() {
    private val worker = Executors.newSingleThreadExecutor()
    private val holders = LinkedBlockingQueue<IBinder>()
    private val files = mutableMapOf<String, Uri>()
    private var held: ParcelFileDescriptor? = null
    private val many = mutableListOf<ParcelFileDescriptor>()
    private lateinit var results: TextView

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, service: IBinder) {
            holders.add(service)
        }

        override fun onServiceDisconnected(name: ComponentName) = Unit
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if (Build.TYPE !in listOf("eng", "userdebug")) {
            finish()
            return
        }
        // The results stay readable while Android is locked.
        setShowWhenLocked(true)
        results = TextView(this)
        setContentView(LinearLayout(this).apply {
            fitsSystemWindows = true
            orientation = LinearLayout.VERTICAL
            button("Choose folder") {
                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), 1)
            }
            button("1. Reopen under load") { check("reopen", ::reopen) }
            button("2. Pass a descriptor") { check("passed", ::pass) }
            button("3. Cancel") { check("cancelled", ::cancel) }
            button("4. Lock") { check("locked", ::lock) }
            button("5. Hold a save") { check("hold", ::hold) }
            button("6. Finish the save") { check("finish", ::finishHeld) }
            button("7. Open or close too many") { check("many", ::tooMany) }
            addView(results)
        })
    }

    private fun LinearLayout.button(label: String, action: () -> Unit) {
        addView(Button(context).apply {
            text = label
            isAllCaps = false
            setOnClickListener { action() }
        })
    }

    /** No file contents or document IDs. */
    private fun say(line: String) {
        Log.i("EmulatteSaves", line)
        runOnUiThread { results.text = listOf(line, results.text).joinToString("\n") }
    }

    private fun check(name: String, body: () -> String) {
        worker.execute {
            say("$name started")
            say(runCatching { "PASS $name: ${body()}" }.getOrElse { "FAIL $name: $it" })
        }
    }

    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        val tree = data?.data
        if (result != RESULT_OK || tree == null || tree.authority != AUTHORITY) {
            say("FAIL folder: choose the folder under Mac")
            return
        }
        check("folder") {
            files.clear()
            val root = DocumentsContract.getTreeDocumentId(tree)
            contentResolver.query(DocumentsContract.buildChildDocumentsUriUsingTree(tree, root),
                arrayOf("document_id", "_display_name"), null, null, null)!!.use {
                while (it.moveToNext()) {
                    files[it.getString(1)] =
                        DocumentsContract.buildDocumentUriUsingTree(tree, it.getString(0))
                }
            }
            "${files.size} files"
        }
    }

    private fun uri(name: String) = checkNotNull(files[name]) { "$name is not in the folder" }

    private fun open(name: String, mode: String) =
        checkNotNull(contentResolver.openFileDescriptor(uri(name), mode))

    private fun write(file: ParcelFileDescriptor, text: String, offset: Int = 0) {
        val bytes = text.toByteArray()
        check(Os.pwrite(file.fileDescriptor, bytes, 0, bytes.size, offset.toLong()) == bytes.size) {
            "short write"
        }
    }

    private fun read(file: ParcelFileDescriptor): String {
        val bytes = ByteArray(1 shl 16)
        var size = 0
        while (size < bytes.size) {
            val count = Os.pread(file.fileDescriptor, bytes, size, bytes.size - size, size.toLong())
            if (count == 0) break
            size += count
        }
        return String(bytes, 0, size)
    }

    private fun original(name: String) = open(name, "r").use { read(it) }.also {
        check(it == "original\n") { "$name was used before. Make the files again" }
    }

    /** Android tells the Mac of a close after the app has gone on. */
    private fun settles(name: String, expected: String) {
        var found = ""
        repeat(50) {
            found = runCatching { open(name, "r").use { read(it) } }.getOrDefault("unreadable")
            if (found == expected) return
            SystemClock.sleep(100)
        }
        error("$name has ${found.length} characters, not the expected ${expected.length}")
    }

    /** The app is told of the failure, or it could not know that its save is lost. */
    private fun fails(what: String, call: () -> Unit) {
        try {
            call()
        } catch (expected: ErrnoException) {
            return
        }
        error("$what went through")
    }

    private fun reopen(): String {
        val sides = files.keys.filter { it.startsWith("side-") }
        check(sides.size == 56) { "${sides.size} side files, not 56" }
        val times = mutableListOf<Long>()
        try {
            repeat(100) { round ->
                // Each of these can meet its own close of the last round too.
                val others = sides.map { name -> open(name, "wt").also { write(it, "$name $round") } }
                val save = open("save.txt", "wt")
                val text = "round $round " + "x".repeat(round * 100)
                write(save, text)
                // Android passes on 32 closes at a time. This one is behind 56, so the open
                // below should come first.
                others.forEach { it.close() }
                save.close()
                val start = SystemClock.elapsedRealtime()
                open("save.txt", if (round % 2 == 0) "rw" else "rwt").use {
                    times += SystemClock.elapsedRealtime() - start
                    val found = read(it)
                    check(found == if (round % 2 == 0) text else "") { "round $round lost its save" }
                    write(it, text)
                }
            }
        } catch (e: FileNotFoundException) {
            error("refused after ${times.size} rounds: ${e.message}")
        }
        settles("save.txt", "round 99 " + "x".repeat(9_900))
        sides.forEach { settles(it, "$it 99") }
        times.sort()
        return "100 rounds, half in ${times[50]} ms, longest ${times.last()} ms"
    }

    private fun pass(): String {
        original("passed.txt")
        check(bindService(Intent(this, HolderService::class.java), connection, BIND_AUTO_CREATE))
        try {
            val holder = checkNotNull(holders.poll(10, TimeUnit.SECONDS)) { "no second process" }
            open("passed.txt", "wt").use {
                write(it, "$HALF it, ")
                call(holder, HOLD, it)
            }
            val cancelled = cancelWait()
            check(cancelled < 1_500) { "cancelled after $cancelled ms" }
            val waited = refused()
            check(waited >= 2_000) { "refused after only $waited ms" }
            val again = refused()
            check(again < 1_000) { "waited again, for $again ms" }
            call(holder, FINISH, null)
            settles("passed.txt", "$HALF it, and the rest")
            return "cancelled after $cancelled ms, refused after $waited ms and then $again ms, " +
                "saved whole"
        } finally {
            unbindService(connection)
        }
    }

    /** How long an open of the file that the second process saves takes to fail. */
    private fun refused(): Long {
        val start = SystemClock.elapsedRealtime()
        try {
            open("passed.txt", "rw").close()
        } catch (expected: FileNotFoundException) {
            check(expected.message.orEmpty().contains("still being saved")) { "$expected" }
            return SystemClock.elapsedRealtime() - start
        }
        error("opened a file that the second process is still saving")
    }

    /** Cancels such an open after half a second. */
    private fun cancelWait(): Long {
        val signal = CancellationSignal()
        val start = SystemClock.elapsedRealtime()
        results.postDelayed(signal::cancel, 500)
        try {
            contentResolver.openFileDescriptor(uri("passed.txt"), "rw", signal)?.close()
        } catch (expected: OperationCanceledException) {
            return SystemClock.elapsedRealtime() - start
        }
        error("opened a file after cancelling")
    }

    private fun call(holder: IBinder, code: Int, file: ParcelFileDescriptor?) {
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            if (file != null) data.writeFileDescriptor(file.fileDescriptor)
            check(holder.transact(code, data, reply, 0) && reply.readInt() == 1) { "second process" }
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    private fun cancel(): String {
        for (mode in MODES) {
            val name = "cancelled-$mode.txt"
            original(name)
            val signal = CancellationSignal()
            // ContentResolver lets go of the signal once the file is open. This does not.
            val client = checkNotNull(contentResolver.acquireUnstableContentProviderClient(uri(name)))
            client.use { checkNotNull(it.openFile(uri(name), mode, signal)) }.use {
                write(it, HALF)
                signal.cancel()
                // The signal travels on its own.
                SystemClock.sleep(1_000)
                fails("a write to $name") { write(it, "x", HALF.length) }
            }
            settles(name, "original\n")
        }
        return "three originals kept"
    }

    private fun lock(): String {
        val keyguard = getSystemService(KeyguardManager::class.java)
        check(keyguard.isDeviceSecure) { "set a PIN first" }
        val names = MODES.map { "locked-$it.txt" } + "locked-sync.txt"
        (names + "complete.txt").forEach { original(it) }
        val open = names.map { open(it, it.removePrefix("locked-").removeSuffix(".txt")
            .replace("sync", "wt")) }
        val complete = open("complete.txt", "wt")
        try {
            open.forEach { write(it, HALF) }
            write(complete, "complete\n")
            say("Lock Android now")
            awaitLock(keyguard, true)
            open.dropLast(1).forEach { file -> fails("a write") { write(file, "x", HALF.length) } }
            fails("a sync") { Os.fsync(open.last().fileDescriptor) }
        } finally {
            (open + complete).forEach { it.close() }
        }
        say("Unlock Android now")
        awaitLock(keyguard, false)
        names.forEach { settles(it, "original\n") }
        settles("complete.txt", "complete\n")
        return "four originals kept, one save arrived"
    }

    private fun awaitLock(keyguard: KeyguardManager, locked: Boolean) {
        repeat(600) {
            if (keyguard.isDeviceLocked == locked) {
                // The guest service asks Android for itself.
                SystemClock.sleep(1_000)
                return
            }
            SystemClock.sleep(500)
        }
        error("no change in five minutes")
    }

    private fun hold(): String {
        original("held.txt")
        check(held == null) { "already holding" }
        held = open("held.txt", "wt").also { write(it, HALF) }
        return "holding held.txt"
    }

    private fun finishHeld(): String {
        checkNotNull(held) { "nothing held" }.use { write(it, " it, and the rest", HALF.length) }
        held = null
        settles("held.txt", "$HALF it, and the rest")
        return "saved whole"
    }

    /** Holds as many files as Android lets one app open, for the guest's heap. */
    private fun tooMany(): String {
        if (many.isNotEmpty()) {
            many.forEach { it.close() }
            many.clear()
            return "closed them"
        }
        val name = checkNotNull(files.keys.minOrNull()) { "the folder is empty" }
        while (true) {
            try {
                many += open(name, "r")
            } catch (refused: FileNotFoundException) {
                check(refused.message.orEmpty().contains("Too many Mac files are open")) { "$refused" }
                return "${many.size} files open. Click again to close them"
            }
        }
    }

    override fun onDestroy() {
        worker.execute { (many + listOfNotNull(held)).forEach { it.close() } }
        worker.shutdown()
        super.onDestroy()
    }

    companion object {
        const val HOLD = IBinder.FIRST_CALL_TRANSACTION
        const val FINISH = HOLD + 1
    }
}

/** Keeps a file open in a process of its own after the app has closed it. */
class HolderService : Service() {
    private var file: ParcelFileDescriptor? = null

    override fun onBind(intent: Intent): IBinder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            when (code) {
                SaveActivity.HOLD -> file = data.readFileDescriptor()
                SaveActivity.FINISH -> checkNotNull(file).use {
                    val rest = "and the rest".toByteArray()
                    Os.pwrite(it.fileDescriptor, rest, 0, rest.size, "$HALF it, ".length.toLong())
                }
                else -> return super.onTransact(code, data, reply, flags)
            }
            reply?.writeInt(1)
            return true
        }
    }

    override fun onDestroy() {
        file?.close()
        super.onDestroy()
    }
}
