package org.local.emulatte.lab

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.util.Log
import android.text.InputType
import android.text.method.PasswordTransformationMethod
import android.view.SurfaceControlViewHost
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.webkit.WebView
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent

const val SECRET = "LabOnly729"

class LabActivity : ComponentActivity() {
    private val hosts = mutableListOf<SurfaceControlViewHost>()
    private val revealed get() = intent.getBooleanExtra("revealed", false)
    private val animated get() = intent.getBooleanExtra("animated", false)
    private val signup get() = intent.getBooleanExtra("signup", false)
    private val form get() = intent.getIntExtra("form", 0)

    private fun trace(step: String) {
        if (Log.isLoggable("EmulatteLab", Log.DEBUG)) {
            val panel = display ?: return
            Log.d("EmulatteLab", "${panel.displayId} fixture $step")
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if (Build.TYPE !in listOf("eng", "userdebug")) {
            finish()
            return
        }
        val mode = intent.getStringExtra("case") ?: "native"
        when (mode) {
            "restart", "fresh" -> restartForm(state, mode == "fresh")
            "compose" -> {
                trace("compose")
                setContent { ComposeForm(revealed, animated, signup, form, ::trace) }
            }
            "compose-list" -> setContent { PasswordList() }
            "tree" -> setContentView(treeDetails(this))
            "views" -> setContentView(manyViews(this, animated,
                grouped = intent.getBooleanExtra("grouped", false),
                mixed = intent.getBooleanExtra("mixedViews", false),
                nested = intent.getBooleanExtra("nestedViews", false),
                token = intent.getIntExtra("typingToken", 0)))
            "long-text" -> setContentView(longText(this))
            "web", "web-list" -> {
                val page = if (mode == "web-list") "list" else "form"
                setContentView(WebView(this).apply {
                    settings.javaScriptEnabled = true
                    settings.allowContentAccess = false
                    settings.allowFileAccess = false
                    val flags = listOf(page, revealed, animated, signup, form).joinToString("-")
                    loadUrl("file:///android_asset/lab.html#$flags")
                })
            }
            "nested" -> {
                trace("nested")
                setContentView(embedded(this, 2))
            }
            "large" -> setContentView(column(this).apply {
                // Visible, independent views near the guest's one MiB snapshot text budget.
                repeat(240) { row ->
                    addView(TextView(context).apply {
                        text = "Row $row " + "x".repeat(4080)
                        isSingleLine = true
                    }, -1, 1)
                }
            })
            "blank" -> setContentView(TextView(this).apply { text = "Lab ready" })
            else -> setContentView(nativeForm(this))
        }
    }

    // Keep the task and view creation order, but replace the password with a plain label.
    private fun restartForm(state: Bundle?, fresh: Boolean) {
        val target = object : View.AccessibilityDelegate() {
            override fun onInitializeAccessibilityNodeInfo(host: View, info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(host, info)
                info.extras.putInt("org.local.emulatte.lab.restartPid", Process.myPid())
            }
        }
        val restored = state != null && state.getInt("task") == taskId &&
            state.getInt("pid") != Process.myPid()
        setContentView(column(this).apply {
            if (restored || fresh) {
                addView(TextView(context).apply {
                    accessibilityDelegate = target
                    text = "Send"
                })
                addView(Button(context).apply {
                    text = "Restored"
                    isAllCaps = false
                    setOnClickListener { finishAndRemoveTask() }
                })
            } else {
                addView(EditText(context).apply {
                    inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
                    setText(SECRET)
                    accessibilityDelegate = target
                    isFocusable = false
                })
                addView(Button(context).apply {
                    text = "Sign in"
                    isAllCaps = false
                    setOnClickListener {
                        startActivity(Intent(this@LabActivity, CoverActivity::class.java))
                    }
                })
            }
        })
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        if (intent.getStringExtra("case") == "restart") {
            outState.putInt("task", taskId)
            outState.putInt("pid", Process.myPid())
        }
    }

    private fun column(context: Context) = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        fitsSystemWindows = true
    }

    private fun nativeForm(context: Context) = column(context).apply {
        addView(TextView(context).apply { text = "Lab native $form" })
        val password = EditText(context).apply {
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
            setText(SECRET)
            if (revealed) transformationMethod = null
        }
        addView(password)
        addView(Button(context).apply {
            isAllCaps = false
            text = if (revealed) "Hide" else "Reveal"
            setOnClickListener {
                val hidden = password.transformationMethod != null
                password.transformationMethod = if (hidden) null else PasswordTransformationMethod.getInstance()
                text = if (hidden) "Hide" else "Reveal"
            }
        })
        addView(EditText(context).apply { setText("user$form@example.test") })
        if (signup) addView(EditText(context).apply { setText("Name $form") })
        addView(Button(context).apply {
            text = "Continue"
            isAllCaps = false
            isFocusableInTouchMode = true
        })
        if (animated) addView(object : TextView(context), Runnable {
            var tick = 0
            override fun run() {
                text = "Tick ${++tick}"
                translationX = (tick % 10).toFloat()
                postDelayed(this, 300)
            }
            override fun onAttachedToWindow() { super.onAttachedToWindow(); run() }
            override fun onDetachedFromWindow() { removeCallbacks(this); super.onDetachedFromWindow() }
        })
        password.post { password.requestFocus() }
    }

    @Suppress("DEPRECATION")
    private fun embedded(context: Context, depth: Int): SurfaceView = SurfaceView(context).apply {
        setZOrderOnTop(true)
        holder.addCallback(object : SurfaceHolder.Callback {
            private var child: SurfaceControlViewHost? = null
            override fun surfaceCreated(holder: SurfaceHolder) {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                if (child != null) {
                    child?.relayout(width, height)
                    return
                }
                val host = SurfaceControlViewHost(context, display, hostToken)
                hosts.add(host)
                child = host
                val root = if (depth == 1) nativeForm(context) else embedded(context, depth - 1)
                host.setView(root, width, height)
                setChildSurfacePackage(requireNotNull(host.surfacePackage))
                trace(if (depth == 1) "inner" else "outer")
            }
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                child?.let { if (hosts.remove(it)) it.release() }
                child = null
            }
        })
    }

    override fun onDestroy() {
        val children = hosts.toList()
        hosts.clear()
        children.asReversed().forEach { it.release() }
        super.onDestroy()
    }
}

/** Remain visible in another process while Android kills the stopped sign-in activity. */
class CoverActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        setContentView(Button(this).apply {
            text = "Reopen"
            isAllCaps = false
            setOnClickListener { finish() }
        })
    }
}
