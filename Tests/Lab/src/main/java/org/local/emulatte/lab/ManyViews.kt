package org.local.emulatte.lab

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.text.InputType
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeProvider
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView

private const val COLUMNS = 40

/** Close to the 1 MiB of text that one snapshot can carry, in three bytes a character. */
private val TEXT = "語".repeat(144)

/**
 * A button, a field and as many text views as the guest reads, all on screen. The line at the top
 * changes ten times a second for two seconds of every three, so the guest also gets quiet moments.
 */
fun manyViews(
    context: Context, animated: Boolean, grouped: Boolean, mixed: Boolean, nested: Boolean, token: Int
) = LinearLayout(context).apply {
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
    val editor = if (token in 1..0xffffff) TypingField(context, token) else EditText(context)
    addView(editor.apply {
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        isSingleLine = true
    })
    addView(VirtualViews(context, grouped, mixed, nested), LinearLayout.LayoutParams(-1, 0, 1f))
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

/** Draw the session and the known lab prefix in the same display list as the letters. */
private class TypingField(context: Context, private val token: Int) : EditText(context) {
    private val ink = Paint().apply { isAntiAlias = false }

    override fun getAccessibilityClassName(): CharSequence = EditText::class.java.name

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val value = text
        val length = if (value != null && "abcdefghij".startsWith(value)) value.length else 15
        // lab_frames.py reads just the centre pixel of each cell, most significant bit first.
        val bits = (0xb6L shl 32) or (token.toLong() shl 8) or
            ((length shl 4) or (length xor 15)).toLong()
        val left = (scrollX + width - 168).toFloat()
        val top = (scrollY + 8).toFloat()
        for (i in 0 until 40) {
            ink.color = if ((bits and (1L shl (39 - i))) == 0L) Color.BLACK else Color.WHITE
            val x = left + 4 * i
            canvas.drawRect(x, top, x + 4, top + 4, ink)
        }
    }
}

/** One view that describes thousands. Real ones would not fit in this app fifteen times over. */
private class VirtualViews(
    context: Context, grouped: Boolean, mixed: Boolean, nested: Boolean
) : View(context) {
    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    private val provider = object : AccessibilityNodeProvider() {
        private val ids = VirtualIds(grouped, mixed, nested, HOST_VIEW_ID)

        override fun createAccessibilityNodeInfo(id: Int): AccessibilityNodeInfo? {
            val children = ids.children(id) ?: return null
            val host = this@VirtualViews
            if (id == HOST_VIEW_ID) {
                return AccessibilityNodeInfo(host).also {
                    host.onInitializeAccessibilityNodeInfo(it)
                    for (child in children) it.addChild(host, child)
                }
            }
            val at = IntArray(2)
            host.getLocationOnScreen(at)
            val rows = ids.leafCount / COLUMNS
            val rowHeight = maxOf(1, host.height / rows)
            fun top(child: Int) = at[1] + child / COLUMNS * host.height / rows
            return AccessibilityNodeInfo(host, id).apply {
                setParent(host, ids.parent(id))
                packageName = context.packageName
                isEnabled = true
                isVisibleToUser = host.isShown
                if (children.isEmpty()) {
                    className = TextView::class.java.name
                    text = TEXT
                    val left = at[0] + id % COLUMNS * host.width / COLUMNS
                    val y = top(id)
                    setBoundsInScreen(Rect(left, y, left + host.width / COLUMNS, y + rowHeight))
                } else {
                    // The guest reads each layout but promotes its children into the snapshot.
                    className = LinearLayout::class.java.name
                    for (child in children) addChild(host, child)
                    setBoundsInScreen(Rect(at[0], top(ids.firstLeaf(id)), at[0] + host.width,
                        top(ids.lastLeaf(id)) + rowHeight))
                }
            }
        }
    }

    override fun getAccessibilityNodeProvider(): AccessibilityNodeProvider = provider
}
