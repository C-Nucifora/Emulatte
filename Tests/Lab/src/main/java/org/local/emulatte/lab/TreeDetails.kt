package org.local.emulatte.lab

import android.content.Context
import android.content.res.Configuration
import android.text.InputType
import android.text.SpannableString
import android.text.Spanned
import android.text.style.ClickableSpan
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.BasicText
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.semantics.Role
import java.util.Locale

/** One small panel. Only the Compose controls use French resources. */
fun treeDetails(context: Context) = LinearLayout(context).apply {
    orientation = LinearLayout.VERTICAL
    fitsSystemWindows = true
    addView(object : TextView(context) {
        override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
            super.onInitializeAccessibilityNodeInfo(info)
            info.containerTitle = "Contact details"
        }
    }.apply {
        text = "Address"
        isAccessibilityHeading = true
        accessibilityPaneTitle = "Checkout"
    })
    val code = object : EditText(context) {
        override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
            super.onInitializeAccessibilityNodeInfo(info)
            info.error = "Too short"
        }
    }.apply {
        id = View.generateViewId()
        setText("123")
        tooltipText = "Enter four digits"
    }
    addView(TextView(context).apply {
        text = "Postal code"
        labelFor = code.id
    })
    addView(code)
    addView(object : EditText(context) {
        override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
            super.onInitializeAccessibilityNodeInfo(info)
            info.error = SECRET
        }
    }.apply {
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
        setText(SECRET)
    })
    val result = TextView(context).apply { text = "No link opened" }
    addView(TextView(context).apply {
        val paragraph = SpannableString("📖 Read help or terms")
        for (word in listOf("help", "terms")) {
            val start = paragraph.indexOf(word)
            paragraph.setSpan(object : ClickableSpan() {
                override fun onClick(widget: View) { result.text = "Opened $word" }
            }, start, start + word.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        text = paragraph
    })
    addView(result)
    addView(TextView(context).apply {
        isSingleLine = true
        text = "x".repeat(16_385)
    })
    val french = Configuration(context.resources.configuration).apply { setLocale(Locale.FRENCH) }
    addView(ComposeView(context.createConfigurationContext(french)).apply {
        setContent {
            Column {
                BasicText("Alerts", Modifier.toggleable(true, role = Role.Switch) {})
                BasicText("Delivery", Modifier.selectable(true, role = Role.Tab) {})
            }
        }
    })
}

/** One text view with more text than a link near its start could once have. */
fun longText(context: Context) = TextView(context).apply {
    val start = "Read the Terms first. "
    val content = SpannableString(start + "word ".repeat(1_800))
    val link = start.indexOf("Terms")
    content.setSpan(object : ClickableSpan() {
        override fun onClick(widget: View) { text = "Opened terms" }
    }, link, link + "Terms".length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    text = content
}
