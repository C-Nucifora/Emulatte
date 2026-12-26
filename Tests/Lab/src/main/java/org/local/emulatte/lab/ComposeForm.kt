package org.local.emulatte.lab

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
private fun Entry(initial: String, password: Boolean, revealed: Boolean = false,
                  modifier: Modifier = Modifier) {
    var value by remember { mutableStateOf(initial) }
    BasicTextField(value, { value = it }, modifier.fillMaxWidth().height(44.dp).padding(8.dp),
        singleLine = true,
        keyboardOptions = KeyboardOptions(keyboardType =
            if (password) KeyboardType.Password else KeyboardType.Text),
        visualTransformation = if (password && !revealed) PasswordVisualTransformation()
            else VisualTransformation.None)
}

@Composable
private fun Control(title: String, click: () -> Unit) {
    BasicText(title, Modifier.clickable(role = Role.Button, onClick = click).padding(10.dp))
}

@Composable
fun ComposeForm(initial: Boolean, animated: Boolean, signup: Boolean, number: Int,
                trace: (String) -> Unit) {
    val focus = remember { FocusRequester() }
    var revealed by remember { mutableStateOf(initial) }
    Column(Modifier.systemBarsPadding().padding(12.dp)) {
        BasicText("Lab compose $number")
        Entry(SECRET, true, revealed, Modifier.focusRequester(focus))
        Control(if (revealed) "Hide" else "Reveal") {
            trace("click")
            revealed = !revealed
        }
        LaunchedEffect(revealed) { trace(if (revealed) "revealed" else "hidden") }
        Entry("user$number@example.test", false)
        if (signup) Entry("Name $number", false)
        Control("Continue") {}
        if (animated) {
            var tick by remember { mutableIntStateOf(0) }
            LaunchedEffect(Unit) { while (true) { delay(300); tick++ } }
            BasicText("Tick $tick", Modifier.offset(x = (tick % 10).dp))
        }
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

@Composable
fun PasswordList() {
    val state = rememberLazyListState()
    val scope = rememberCoroutineScope()
    Column(Modifier.systemBarsPadding().padding(12.dp)) {
        BasicText("Lab rows ${state.firstVisibleItemIndex + 1}")
        Control("Next rows") {
            scope.launch { state.scrollToItem(minOf(995, state.firstVisibleItemIndex + 5)) }
        }
        LazyColumn(Modifier.height(220.dp), state = state, userScrollEnabled = false) {
            items(1000, key = { it }) { Entry("$SECRET$it", true) }
        }
    }
}
