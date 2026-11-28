package com.viabox.floodmap

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

// The Agents tab: this phone's agent and the agents on phones in reach. The owner types one line; the agents do the rest.

private val Gray = Color(0xFF8E8E93)
private val Green = Color(0xFF30D158)

@Composable
private fun EngineTag(l: AgentLine) {
    if (l.engine.isEmpty()) return
    val (label, color) = when (l.engine) {
        "Gemini" -> "Gemini · cloud" to Accent
        "On device" -> "Gemini Nano · on this phone" to Green
        else -> "No model · rules on this phone" to Gray
    }
    Text(label + if (l.ms > 0) " · ${l.ms} ms" else "", color = color, fontSize = 10.sp, fontWeight = FontWeight.Bold)
}

@Composable
private fun Bubble(l: AgentLine) {
    if (l.who == "tool") {
        Text(l.text, color = Gray, fontSize = 12.sp, modifier = Modifier.fillMaxWidth().padding(horizontal = 6.dp))
        return
    }
    val right = l.who == "owner" || l.who == "mine"
    val bg = when (l.who) { "owner" -> Color(0xFF3A3A3C); "mine" -> Color(0xFF0B3D91); else -> CardBg }
    val name = when (l.who) { "owner" -> "You"; "mine" -> "Your agent ${Mesh.myId}"; else -> "Agent ${l.who}" }
    Box(Modifier.fillMaxWidth(), contentAlignment = if (right) Alignment.CenterEnd else Alignment.CenterStart) {
        Column(Modifier.widthIn(max = 320.dp).background(bg, RoundedCornerShape(14.dp)).padding(horizontal = 12.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name, color = Gray, fontSize = 11.sp, fontWeight = FontWeight.Bold)
            Text(l.text, color = Color.White, fontSize = 15.sp)
            EngineTag(l)
        }
    }
}

@Composable
private fun Card(c: MeshCard) {
    val plan = c.kind == "plan"
    Column(Modifier.fillMaxWidth().background(if (plan) Color(0xFF0E3B1E) else CardBg, RoundedCornerShape(14.dp))
        .clickable(enabled = c.route) { UI.tab = 1 }.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (plan) Text("YOUR AGENT WORKED OUT", color = Green, fontSize = 11.sp, fontWeight = FontWeight.Black)
        Text(c.title, color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
        Text(c.detail, color = Color.White, fontSize = 14.sp)
        if (c.status.isNotEmpty()) Text(c.status, color = if (plan) Green else Gray, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        if (c.route) Text("Tap to see the route on the map", color = Accent, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
fun AgentsScreen(requestLocation: () -> Unit) {
    if (UI.settings) {
        Column(Modifier.fillMaxSize()) {
            TextButton(onClick = { UI.settings = false }) { Text("‹ Agents", color = Accent, fontSize = 16.sp) }
            SettingsScreen(requestLocation)
        }
        return
    }
    val ctx = LocalContext.current.applicationContext
    var text by remember { mutableStateOf("") }
    val list = rememberLazyListState()
    val n = Mesh.log.size
    LaunchedEffect(n) { if (n > 0) list.animateScrollToItem(n - 1) }
    Column(Modifier.fillMaxSize().padding(horizontal = 14.dp)) {
        Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("Agents", color = Color.White, fontSize = 28.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
            IconButton(onClick = { UI.settings = true }) { Icon(Icons.Filled.Settings, "Settings", tint = Color.White) }
        }
        Column(Modifier.fillMaxWidth().background(CardBg, RoundedCornerShape(14.dp)).padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("My agent talks to agents nearby", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Text(if (!Mesh.on) "Off. Nothing leaves this phone."
                         else if (Mesh.peers.isEmpty()) "On as ${Mesh.myId} · no agent in reach yet"
                         else "On as ${Mesh.myId} · ${Mesh.peers.size} agent${if (Mesh.peers.size == 1) "" else "s"} in reach: ${Mesh.peers.joinToString(", ")}",
                        color = if (Mesh.on && Mesh.peers.isNotEmpty()) Green else Gray, fontSize = 13.sp)
                }
                Switch(Mesh.on, { if (it) Mesh.start(ctx) else Mesh.stop(ctx) })
            }
            Text("Phone to phone on the same Wi-Fi or hotspot, with no internet. Names, numbers and addresses are taken out on this phone first. Agents share what their owners know, never where a person is.",
                color = Gray, fontSize = 12.sp)
        }
        // the newest result stays in view above the conversation
        Mesh.cards.firstOrNull()?.let { Box(Modifier.padding(top = 8.dp)) { Card(it) } }
        LazyColumn(Modifier.weight(1f).padding(vertical = 8.dp), state = list, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items(Mesh.cards.drop(1), key = { "c" + it.id }) { Card(it) }
            if (Mesh.log.isEmpty()) item {
                Text("Tell your agent what you need or what you see. It asks the agents on phones nearby, and they answer from what their owners reported.",
                    color = Gray, fontSize = 14.sp, modifier = Modifier.padding(6.dp))
            }
            items(Mesh.log.toList(), key = { it.id }) { Bubble(it) }
        }
        Mesh.lastScrub?.let { Text(it, color = Color(0xFFFF9F0A), fontSize = 12.sp, modifier = Modifier.padding(bottom = 4.dp)) }
        Row(Modifier.fillMaxWidth().padding(bottom = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(text, { text = it }, placeholder = { Text("I need… / I see…") }, modifier = Modifier.weight(1f), enabled = Mesh.on, maxLines = 3)
            val ok = Mesh.on && !Mesh.busy && text.isNotBlank()
            Button(onClick = { val t = text; text = ""; App.scope.launch { Mesh.ask(t) } }, enabled = ok) { Text("Send", color = if (ok) Color.White else Color.Gray) }
            Button(onClick = { val t = text.ifBlank { "I am trapped by the water and need rescue." }; text = ""; App.scope.launch { Mesh.ask(t, sos = true) } },
                enabled = Mesh.on && !Mesh.busy, colors = ButtonDefaults.buttonColors(containerColor = Warn)) { Text("SOS", color = Color.White, fontWeight = FontWeight.Black) }
        }
    }
}
