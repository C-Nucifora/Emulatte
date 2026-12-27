package org.local.emulatte.lab

import android.content.Context
import android.graphics.Rect
import android.text.InputType
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeProvider
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView

private const val COUNT = 2_400
private const val COLUMNS = 40

/** Close to the 1 MiB of text that one snapshot can carry, in three bytes a character. */
private val TEXT = "語".repeat(144)

/**
 * A button, a field and as many text views as the guest reads, all on screen. The line at the top
 * changes ten times a second for two seconds of every three, so the guest also gets quiet moments.
 */
fun manyViews(context: Context, animated: Boolean) = LinearLayout(context).apply {
    orientation = LinearLayout.VERTICAL
    fitsSystemWindows = true
    var clicks = 0
    val line = TextView(context).apply { text = "Lab line" }
    addView(line)
    addView(Button(context).apply {
        text = "Count 0"
        isAllCaps = false
        setOnClickListener { text = "Count ${++clicks}" }
    })
    addView(EditText(context).apply {
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        isSingleLine = true
    })
    addView(VirtualViews(context), LinearLayout.LayoutParams(-1, 0, 1f))
    if (animated) {
        var tick = 0
        line.post(object : Runnable {
            override fun run() {
                line.text = "Lab line ${++tick}"
                line.postDelayed(this, if (tick % 20 == 0) 1_000L else 100L)
            }
        })
    }
}

/** One view that describes thousands. Real ones would not fit in this app fifteen times over. */
private class VirtualViews(context: Context) : View(context) {
    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    private val provider = object : AccessibilityNodeProvider() {
        override fun createAccessibilityNodeInfo(id: Int): AccessibilityNodeInfo? {
            val host = this@VirtualViews
            if (id == HOST_VIEW_ID) {
                return AccessibilityNodeInfo(host).also {
                    host.onInitializeAccessibilityNodeInfo(it)
                    for (child in 0 until COUNT) it.addChild(host, child)
                }
            }
            if (id !in 0 until COUNT) return null
            val at = IntArray(2)
            host.getLocationOnScreen(at)
            val rows = COUNT / COLUMNS
            val left = at[0] + id % COLUMNS * host.width / COLUMNS
            val top = at[1] + id / COLUMNS * host.height / rows
            return AccessibilityNodeInfo(host, id).apply {
                setParent(host)
                packageName = context.packageName
                className = TextView::class.java.name
                text = TEXT
                isEnabled = true
                isVisibleToUser = host.isShown
                setBoundsInScreen(Rect(left, top, left + host.width / COLUMNS,
                    top + maxOf(1, host.height / rows)))
            }
        }
    }

    override fun getAccessibilityNodeProvider(): AccessibilityNodeProvider = provider
}
