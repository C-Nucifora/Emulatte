package org.local.emulatte.transitions

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.Log
import android.view.Gravity
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowManager.LayoutParams
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.EditText
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.activity.ComponentDialog
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import java.io.File

// Colours are shared with the host scanner in transitions.py.
private val colours = mapOf("password" to "#f9d321", "window" to "#e52036",
    "surface" to "#da19b2", "web" to "#1465e8", "compose" to "#ee7623")

// Keep all three displays producing frames even when the test panel is black.
private class Tick(context: Context) : View(context) {
    private var toggle = false

    override fun onDraw(canvas: android.graphics.Canvas) {
        canvas.drawColor(if (toggle) Color.WHITE else Color.GRAY)
        toggle = !toggle
        postInvalidateOnAnimation()
    }
}

open class Sentinel(private val colour: String) : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor(colour))
            addView(Tick(context), 24, 24)
        })
    }
}

class Primary : Sentinel("#8b2dc3")
class Other : Sentinel("#18c9ed")

class Target : ComponentActivity() {
    private val timer = Handler(Looper.getMainLooper())
    private val journal by lazy { File(filesDir, "events") }
    private var dialog: ComponentDialog? = null
    private var browser: WebView? = null
    private var cycle = 0
    private var active = false
    private val commands = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val scene = intent.getStringExtra("scene") ?: return
            val count = intent.getIntExtra("count", 200)
            val hold = intent.getIntExtra("hold", 400).toLong()
            if (active || scene !in colours || count <= 0 || hold <= 0) return
            active = true
            journal.writeText("")
            cycle = 0
            show(scene, count, hold)
            resultCode = Activity.RESULT_OK
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val backdrop = FrameLayout(this)
        backdrop.setBackgroundColor(Color.parseColor("#24ba62"))
        backdrop.addView(Tick(this), 24, 24)
        val editor = EditText(this).apply {
            isSingleLine = true
            showSoftInputOnFocus = false
            setTextColor(Color.BLACK)
        }
        backdrop.addView(editor, FrameLayout.LayoutParams(-1, 100, Gravity.BOTTOM))
        setContentView(backdrop)
        editor.requestFocus()
        registerReceiver(commands, IntentFilter("$packageName.RUN"), "android.permission.DUMP",
            null, Context.RECEIVER_EXPORTED)
    }

    private fun log(scene: String, action: String) {
        val line = "${System.nanoTime()} $scene $cycle $action"
        Log.i("MirrorTransition", line)
        journal.appendText("$line\n")
    }

    private fun show(scene: String, count: Int, hold: Long) {
        cycle++
        val number = cycle
        val next = ComponentDialog(this, android.R.style.Theme_Material_Light_NoActionBar_Fullscreen)
        dialog = next
        val window = next.window!!
        window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        window.setWindowAnimations(0)
        window.clearFlags(LayoutParams.FLAG_DIM_BEHIND)
        window.addFlags(LayoutParams.FLAG_NOT_FOCUSABLE)
        if (scene == "window") window.addFlags(LayoutParams.FLAG_SECURE)
        val panel = FrameLayout(next.context)
        val colour = Color.parseColor(colours.getValue(scene))
        panel.setBackgroundColor(if (scene == "surface") Color.GRAY else colour)
        fun drawn() {
            if (cycle == number && dialog === next) log(scene, "drawn")
        }
        when (scene) {
            "surface" -> panel.addView(object : SurfaceView(next.context), SurfaceHolder.Callback {
                init {
                    setSecure(true)
                    holder.addCallback(this)
                }
                override fun surfaceCreated(h: SurfaceHolder) {}
                override fun surfaceDestroyed(h: SurfaceHolder) {}
                override fun surfaceChanged(h: SurfaceHolder, format: Int, w: Int, height: Int) {
                    val canvas = h.lockCanvas() ?: return
                    canvas.drawColor(colour)
                    h.unlockCanvasAndPost(canvas)
                    drawn()
                }
            })
            "password" -> panel.addView(EditText(next.context).apply {
                inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
                showSoftInputOnFocus = false
                setText("sample")
            }, field())
            "web" -> {
                val web = WebView(next.context)
                browser = web
                web.webViewClient = object : WebViewClient() {
                    override fun onPageFinished(view: WebView, url: String) {
                        view.postVisualStateCallback(0, object : WebView.VisualStateCallback() {
                            override fun onComplete(id: Long) = drawn()
                        })
                    }
                }
                web.loadDataWithBaseURL(null, "<input type=password value=sample>", "text/html", "UTF-8", null)
                panel.addView(web, FrameLayout.LayoutParams(-1, 100, Gravity.CENTER))
            }
            "compose" -> panel.addView(ComposeView(next.context).apply {
                setContent {
                    BasicTextField(value = "sample", onValueChange = {},
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        visualTransformation = PasswordVisualTransformation())
                }
            }, field())
        }
        next.setContentView(panel)
        val bounds = windowManager.currentWindowMetrics.bounds
        window.setLayout(bounds.width() / 2, bounds.height() / 2)
        window.setGravity(Gravity.CENTER)
        log(scene, "show")
        next.show()
        if (scene != "web" && scene != "surface") {
            panel.viewTreeObserver.registerFrameCommitCallback { drawn() }
        }
        timer.postDelayed({
            log(scene, "hide")
            closePanel()
            timer.postDelayed({
                if (number < count) show(scene, count, hold)
                else {
                    log(scene, "done")
                    active = false
                }
            }, hold)
        }, hold)
    }

    private fun field() = FrameLayout.LayoutParams(-1, -2, Gravity.CENTER)

    private fun closePanel() {
        dialog?.dismiss()
        dialog = null
        browser?.destroy()
        browser = null
    }

    override fun onDestroy() {
        timer.removeCallbacksAndMessages(null)
        unregisterReceiver(commands)
        closePanel()
        super.onDestroy()
    }
}
