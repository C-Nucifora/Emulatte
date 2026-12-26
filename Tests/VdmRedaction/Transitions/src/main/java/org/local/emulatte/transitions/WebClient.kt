package org.local.emulatte.transitions

import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import org.json.JSONObject
import java.io.File

// Chromium 149's SensitiveContentClient writes an explicit mode on each container
// swap, even when it has classified nothing. Reading AUTO on a static page alone
// cannot distinguish that case from a missing client. See the lab README.
internal fun webClientProbe(parent: FrameLayout, hold: Long): WebView {
    val web = WebView(parent.context)
    val provider = WebView.getCurrentWebViewPackage()
    val result = JSONObject()
        .put("provider", provider?.packageName)
        .put("version", provider?.versionName)
        .put("client", "unknown")
    val file = File(parent.context.filesDir, "web-client.json")
    fun report(stage: String) {
        result.put("stage", stage)
        val pending = File(file.parentFile, "web-client.tmp")
        pending.writeText(result.toString())
        check(pending.renameTo(file))
    }
    fun mode(view: View?) = when (view?.contentSensitivity) {
        View.CONTENT_SENSITIVITY_AUTO -> "auto"
        View.CONTENT_SENSITIVITY_SENSITIVE -> "sensitive"
        View.CONTENT_SENSITIVITY_NOT_SENSITIVE -> "not_sensitive"
        else -> "unknown"
    }

    report("loading")
    web.webChromeClient = object : WebChromeClient() {
        private var custom: View? = null
        override fun onShowCustomView(view: View, callback: CustomViewCallback) {
            custom = view
            val container = (view as? FrameLayout)?.takeIf { it.childCount == 1 }?.getChildAt(0)
            result.put("fullscreen", mode(container))
            report("entered")
            parent.addView(view, -1, -1)
            view.postOnAnimation { callback.onCustomViewHidden() }
        }

        override fun onHideCustomView() {
            custom?.let { parent.removeView(it) }
            custom = null
            val full = result.optString("fullscreen")
            val restored = mode(web)
            result.put("restored", restored)
            if (provider?.packageName == "com.android.webview" && provider.versionName == "149.0.7827.5") {
                val explicit = setOf("sensitive", "not_sensitive")
                if (full in explicit && restored in explicit) {
                    result.put("client", "present")
                } else if (full == "auto" && restored == "auto" && result.optString("before") == "auto") {
                    result.put("client", "absent")
                }
            }
            report("done")
        }
    }

    // Only this isolated diagnostic runs script. Its page has no external resources.
    web.settings.javaScriptEnabled = true
    web.settings.blockNetworkLoads = true
    web.webViewClient = object : WebViewClient() {
        override fun onPageFinished(view: WebView, url: String) {
            view.postVisualStateCallback(0, object : WebView.VisualStateCallback() {
                override fun onComplete(id: Long) {
                    view.postDelayed({
                        result.put("before", mode(view))
                        report("requesting")
                        // Deliver a tap to this WebView alone, never to another window.
                        val down = SystemClock.uptimeMillis()
                        fun touch(action: Int) {
                            val event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action,
                                view.width / 2f, view.height / 2f, 0)
                            event.source = InputDevice.SOURCE_TOUCHSCREEN
                            try {
                                view.dispatchTouchEvent(event)
                            } finally {
                                event.recycle()
                            }
                        }
                        touch(MotionEvent.ACTION_DOWN)
                        view.postOnAnimation { touch(MotionEvent.ACTION_UP) }
                    }, hold)
                }
            })
        }
    }
    parent.addView(web, -1, -1)
    web.loadDataWithBaseURL(null, """<input type=password value=sample>
        <script>document.addEventListener('click', () => document.documentElement.requestFullscreen())</script>""",
        "text/html", "UTF-8", null)
    return web
}
