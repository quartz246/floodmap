package com.viabox.floodmap

import android.app.Activity
import android.content.Intent
import android.speech.RecognizerIntent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

val askExamples = listOf("Am I in a flood zone?", "How deep could it get here?", "Where's the nearest shelter?", "Is the river rising?", "What should I do now?", "How do I get to the shelter safely?")

@Composable
fun AskScreen() {
    val scope = rememberCoroutineScope()
    var input by remember { mutableStateOf("") }
    val list = rememberLazyListState()
    fun send(q: String) {
        val t = q.trim(); if (t.isEmpty() || AskModel.busy) return
        input = ""
        scope.launch { AskModel.ask(t, UI.askMode, UI.speak) }
    }
    val voice = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
        if (r.resultCode == Activity.RESULT_OK) r.data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull()?.let { flog.notice("[Flood] voice heard chars=${it.length}"); send(it) }
    }
    LaunchedEffect(AskModel.lines.size) { if (AskModel.lines.isNotEmpty()) list.animateScrollToItem(AskModel.lines.size) }
    Column(Modifier.fillMaxSize()) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("Ask", fontSize = 28.sp, fontWeight = FontWeight.Bold, color = Color.White, modifier = Modifier.weight(1f))
            AskMode.entries.forEach { m ->
                val sel = UI.askMode == m
                Text(m.label, color = if (sel) Color.White else Secondary, fontWeight = if (sel) FontWeight.Bold else FontWeight.Normal, fontSize = 13.sp,
                    modifier = Modifier.padding(start = 4.dp).clip(RoundedCornerShape(12.dp)).background(if (sel) Accent else Color(0xFF2C2C2E)).clickable { UI.askMode = m }.padding(horizontal = 10.dp, vertical = 6.dp))
            }
        }
        LazyColumn(Modifier.weight(1f).padding(horizontal = 14.dp), state = list, verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(Assistant.modelStatus(), color = Secondary, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                    if (AskModel.lines.isEmpty()) Text("Ask about flooding where you are. Works with no internet: offline answers are built on this phone from the saved flood data; online, Gemini in the cloud picks and joins the same sentences.", color = Secondary, fontSize = 18.sp)
                }
            }
            items(AskModel.lines, key = { it.id }) { Bubble(it) }
            if (AskModel.busy) item { CircularProgressIndicator(Modifier.padding(8.dp).size(28.dp)) }
        }
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 14.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            askExamples.forEach { q ->
                Text(q, color = Accent, fontWeight = FontWeight.SemiBold, modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(Color(0xFF1C1C1E)).clickable(enabled = !AskModel.busy) { send(q) }.padding(horizontal = 12.dp, vertical = 9.dp))
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(input, { input = it }, Modifier.weight(1f), placeholder = { Text("Type a question") }, maxLines = 3,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send), keyboardActions = KeyboardActions(onSend = { send(input) }))
            Spacer(Modifier.size(8.dp))
            if (input.isNotBlank()) Box(Modifier.size(52.dp).clip(CircleShape).background(Accent).clickable { send(input) }, contentAlignment = Alignment.Center) { Icon(Icons.AutoMirrored.Filled.Send, "Send", tint = Color.White) }
            else Box(Modifier.size(52.dp).clip(CircleShape).background(Accent).clickable {
                val i = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    .putExtra(RecognizerIntent.EXTRA_LANGUAGE, "en-US").putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
                try { voice.launch(i) } catch (e: Exception) { flog.error("[Flood] voice input unavailable: ${e.message}") }
            }, contentAlignment = Alignment.Center) { Icon(Icons.Filled.Mic, "Speak", tint = Color.White) }
        }
    }
}

@Composable
fun Bubble(l: ChatLine) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = if (l.mine) Arrangement.End else Arrangement.Start) {
        Column(Modifier.widthIn(max = 340.dp).clip(RoundedCornerShape(16.dp)).background(if (l.mine) Accent.copy(alpha = 0.35f) else CardBg).padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            l.source?.let { s ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(s.badge, color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.Black,
                        modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(if (s == AskSource.cloud) Color(0xFF0A60FF) else Color(0xFF1E8E3E)).padding(horizontal = 8.dp, vertical = 3.dp))
                    l.ms?.let { Text("  ${fmt(it / 1000.0, 1)} s", color = Secondary, fontSize = 12.sp) }
                }
            }
            SelectionContainer { Text(l.text, color = Color.White, fontSize = 18.sp) }
            if (l.tools.isNotEmpty()) Text("tools: ${l.tools.joinToString(", ")}", color = Secondary, fontSize = 11.sp)
        }
    }
}
