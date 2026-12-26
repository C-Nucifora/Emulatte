package org.local.emulatte.transitions

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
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

// Colours are shared with the host scanner in transition_report.py.
private val colours = mapOf("password" to "#f9d321", "inline" to "#e2af38",
    "window" to "#e52036", "surface" to "#da19b2", "web" to "#1465e8", "compose" to "#ee7623")

// Keep all three displays producing frames even when the test panel is black.
private class Tick(context: Context) : View(context) {
    private var toggle = false

    override fun onDraw(canvas: Canvas) {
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
    private lateinit var backdrop: FrameLayout
    private var cycle = 0
    private var active = false
    private fun trace(step: String) {
        Log.i("EmulatteCapture", "ns=${System.nanoTime()} source=fixture step=$step")
    }

    private val commands = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val scene = intent.getStringExtra("scene") ?: return
            val count = intent.getIntExtra("count", 200)
            val hold = intent.getIntExtra("hold", 400).toLong()
            if (active || count <= 0 || hold <= 0 ||
                (scene !in colours && scene !in listOf("surface-control", "web-marked",
                    "compose-marked", "web-client", "control", "startup"))) return
            active = true
            journal.writeText("")
            cycle = 0
            when (scene) {
                "control" -> {
                    trace("control_received")
                    backdrop.addView(object : View(context) {
                        private val palette = colours.values + listOf("#8b2dc3", "#18c9ed")
                        private val paint = Paint()
                        override fun onDraw(canvas: Canvas) {
                            palette.forEachIndexed { i, value ->
                                paint.color = Color.parseColor(value)
                                val step = width.toFloat() / palette.size
                                canvas.drawRect(i * step, height / 3f, (i + 1) * step, height * 2f / 3, paint)
                            }
                        }
                    })
                    trace("palette_added")
                    backdrop.viewTreeObserver.registerFrameCommitCallback { trace("palette_committed") }
                }
                "inline" -> {
                    // Commit a clear panel first. Its window and surface survive all cycles.
                    val panel = openPanel(scene)
                    panel.setBackgroundColor(Color.parseColor("#24ba62"))
                    dialog!!.show()
                    panel.viewTreeObserver.registerFrameCommitCallback {
                        timer.postDelayed({ inlineField(panel, count, hold) }, hold)
                    }
                }
                "web-client" -> browser = webClientProbe(backdrop, hold)
                "startup" -> show("password", count, null)
                else -> show(scene, count, hold)
            }
            resultCode = Activity.RESULT_OK
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        backdrop = FrameLayout(this)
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
        trace("target_ready")
    }

    private fun log(scene: String, action: String) {
        val line = "${System.nanoTime()} $scene $cycle $action"
        Log.i("MirrorTransition", line)
        journal.appendText("$line\n")
    }

    private fun password(context: Context) = EditText(context).apply {
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
        showSoftInputOnFocus = false
        setText("sample")
    }

    private fun inlineField(panel: FrameLayout, count: Int, hold: Long) {
        val number = ++cycle
        log("inline", "show")
        panel.setBackgroundColor(Color.parseColor(colours.getValue("inline")))
        panel.addView(password(panel.context), field())
        panel.viewTreeObserver.registerFrameCommitCallback {
            if (cycle == number) log("inline", "drawn")
        }
        timer.postDelayed({
            log("inline", "hide")
            panel.removeAllViews()
            panel.setBackgroundColor(Color.parseColor("#24ba62"))
            timer.postDelayed({
                if (number < count) inlineField(panel, count, hold)
                else finishRun("inline")
            }, hold)
        }, hold)
    }

    private fun finishRun(scene: String) {
        log(scene, "done")
        closePanel()
        active = false
    }

    private fun openPanel(scene: String): FrameLayout {
        val next = ComponentDialog(this, android.R.style.Theme_Material_Light_NoActionBar_Fullscreen)
        dialog = next
        val window = next.window!!
        window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        window.setWindowAnimations(0)
        window.clearFlags(LayoutParams.FLAG_DIM_BEHIND)
        window.addFlags(LayoutParams.FLAG_NOT_FOCUSABLE)
        if (scene == "window") window.addFlags(LayoutParams.FLAG_SECURE)
        val panel = FrameLayout(next.context)
        next.setContentView(panel)
        val bounds = windowManager.currentWindowMetrics.bounds
        window.setLayout(bounds.width() / 2, bounds.height() / 2)
        window.setGravity(Gravity.CENTER)
        return panel
    }

    private fun show(scene: String, count: Int, hold: Long?) {
        val number = ++cycle
        val panel = openPanel(scene)
        val next = dialog!!
        val kind = scene.substringBefore('-')
        val colour = Color.parseColor(colours.getValue(kind))
        // Keep the provider's own sensitivity mode and the field identical in both runs.
        if (scene.endsWith("-marked")) {
            panel.contentSensitivity = View.CONTENT_SENSITIVITY_SENSITIVE
            trace("marked scene=$scene cycle=$number sensitive=${panel.isContentSensitive}")
        }
        fun scheduleHide() {
            if (hold == null) return // Keep the startup password visible across captures.
            timer.postDelayed({
                log(scene, "hide")
                closePanel()
                timer.postDelayed({
                    if (number < count) show(scene, count, hold)
                    else finishRun(scene)
                }, hold)
            }, hold)
        }
        panel.setBackgroundColor(if (kind == "web" || kind == "surface") Color.GRAY else colour)
        fun drawn() {
            if (cycle == number && dialog === next) log(scene, "drawn")
        }
        when (kind) {
            "surface" -> panel.addView(object : SurfaceView(next.context), SurfaceHolder.Callback {
                init {
                    setSecure(scene == "surface")
                    holder.setFormat(PixelFormat.RGBA_8888)
                    holder.addCallback(this)
                }
                override fun surfaceCreated(h: SurfaceHolder) {}
                override fun surfaceDestroyed(h: SurfaceHolder) {}
                override fun surfaceChanged(h: SurfaceHolder, format: Int, w: Int, height: Int) {
                    val canvas = h.lockCanvas() ?: return
                    try {
                        canvas.drawColor(colour)
                    } finally {
                        h.unlockCanvasAndPost(canvas)
                    }
                    trace("surface_posted scene=$scene cycle=$number format=$format width=$w height=$height")
                    drawn()
                }
            })
            "password" -> panel.addView(password(next.context), field())
            "web" -> {
                val web = WebView(next.context)
                browser = web
                var ready = false
                web.webViewClient = object : WebViewClient() {
                    override fun onPageFinished(view: WebView, url: String) {
                        view.postVisualStateCallback(0, object : WebView.VisualStateCallback() {
                            override fun onComplete(id: Long) {
                                if (browser !== view || ready) return
                                ready = true
                                // Only mark pixels after the local password page is ready to draw.
                                log(scene, "show")
                                panel.setBackgroundColor(colour)
                                panel.viewTreeObserver.registerFrameCommitCallback { drawn() }
                                scheduleHide()
                            }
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
        if (kind != "web") log(scene, "show")
        next.show()
        if (kind != "web" && kind != "surface") {
            panel.viewTreeObserver.registerFrameCommitCallback { drawn() }
        }
        if (kind != "web") scheduleHide()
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
