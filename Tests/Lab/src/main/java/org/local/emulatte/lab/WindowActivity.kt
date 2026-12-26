package org.local.emulatte.lab

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.os.Build
import android.os.Bundle
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import java.util.UUID

/** A disposable editor and one known clip for the window-port check. */
class WindowActivity : Activity() {
    private val token = UUID.randomUUID().toString()
    private val clipboard by lazy { getSystemService(ClipboardManager::class.java)!! }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if (Build.TYPE !in listOf("eng", "userdebug")) {
            finish()
            return
        }
        val editor = EditText(this).apply { isSingleLine = true }
        val copy = Button(this).apply {
            text = "Copy sample"
            isAllCaps = false
            setOnClickListener {
                if (clipboard.primaryClipDescription?.label == token) {
                    clearSample()
                    text = "Sample cleared"
                } else if (clipboard.hasPrimaryClip()) {
                    text = "Clipboard occupied"
                } else {
                    clipboard.setPrimaryClip(ClipData.newPlainText(token, "Window sample"))
                    text = "Clear sample"
                }
            }
        }
        setContentView(LinearLayout(this).apply {
            fitsSystemWindows = true
            orientation = LinearLayout.VERTICAL
            addView(editor)
            addView(copy)
        })
        editor.post { editor.requestFocus() }
    }

    private fun clearSample() {
        if (clipboard.primaryClipDescription?.label == token) clipboard.clearPrimaryClip()
    }

    override fun onPause() {
        clearSample()
        super.onPause()
    }
}
