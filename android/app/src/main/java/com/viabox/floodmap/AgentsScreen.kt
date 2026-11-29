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
import androidx.compose.foundation.layout.size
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

private val Gray = Muted
private val Green = SafeGreen

/** Other agents are Agent A, B, C… in the order they first speak; raw ids stay in Settings and logs. */
private fun letters(): Map<String, Int> { val m = LinkedHashMap<String, Int>(); for (l in Mesh.log) if (l.who !in setOf("owner", "mine", "tool") && l.who !in m) m[l.who] = m.size; for (p in Mesh.peers) if (p !in m) m[p] = m.size; return m }
private fun letter(id: String) = ('A' + ((letters()[id] ?: 0) % 26)).toString()
private fun agentColor(id: String) = AgentColors[(letters()[id] ?: 0) % AgentColors.size]
private fun named(t: String): String { var s = t; for (id in letters().keys) s = s.replace(id, "Agent " + letter(id)); return s }
private fun pillText(t: String): String = when {
    t.startsWith("check_shelter → ") -> "Shelter checked" + (t.substringAfter("·", "").trim().let { if (it.isEmpty()) "" else " · $it" })
    t.startsWith("route → ") -> "Route found · " + t.removePrefix("route → ")
    t.startsWith("check_my_owner's_reports → ") -> "Checked my reports · " + t.removePrefix("check_my_owner's_reports → ")
    t.startsWith("privacy · ") -> t.removePrefix("privacy · ").replaceFirstChar { it.uppercase() }
    else -> t.replaceFirstChar { it.uppercase() }
}

@Composable
private fun EngineTag(l: AgentLine) {
    if (l.engine.isEmpty()) return
    val (label, color) = when (l.engine) {
        "Gemini" -> "Gemini · Firebase AI Logic" to Color.White
        "On device" -> "On this phone · Firebase AI Logic" to Color.White
        else -> "No model · rules on this phone" to Color.White.copy(alpha = 0.85f)
    }
    Text(label + if (l.ms > 0) " · ${l.ms} ms" else "", color = color, fontSize = 10.sp, fontWeight = FontWeight.Bold)
}

@Composable
private fun Bubble(l: AgentLine) {
    if (l.who == "tool") {
        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
            Text(pillText(named(l.text)), color = Ink, fontSize = 13.sp, fontWeight = FontWeight.Bold,
                modifier = Modifier.background(Color.White, RoundedCornerShape(50)).padding(horizontal = 12.dp, vertical = 6.dp))
        }
        return
    }
    val right = l.who == "owner" || l.who == "mine"
    val bg = when (l.who) { "owner" -> Ink; "mine" -> Orange; else -> agentColor(l.who).copy(alpha = 0.18f) }      // each other agent has its own tint
    val name = when (l.who) { "owner" -> "You"; "mine" -> "Your agent"; else -> "Agent ${letter(l.who)}" }
    Box(Modifier.fillMaxWidth(), contentAlignment = if (right) Alignment.CenterEnd else Alignment.CenterStart) {
        Column(Modifier.widthIn(max = 320.dp).background(bg, RoundedCornerShape(14.dp)).padding(horizontal = 12.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name.uppercase(), color = if (right) Color.White.copy(alpha = 0.8f) else agentColor(l.who), fontSize = 11.sp, fontWeight = FontWeight.Black)
            Text(named(l.text), color = if (right) Color.White else Ink, fontSize = 16.sp)
            EngineTag(l)
        }
    }
}

@Composable
private fun Card(c: MeshCard) {
    val plan = c.kind == "plan"
    Column(Modifier.fillMaxWidth().background(if (plan) Ink else Ink2, RoundedCornerShape(24.dp))
        .clickable(enabled = c.route) { UI.tab = 1 }.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (plan) Text("YOUR AGENT WORKED IT OUT", color = Orange, fontSize = 12.sp, fontWeight = FontWeight.Black)
        Text(c.title, color = Color.White, fontSize = 28.sp, fontWeight = FontWeight.Black, lineHeight = 30.sp)
        Text(named(c.detail), color = Color.White.copy(alpha = 0.85f), fontSize = 15.sp)
        if (c.status.isNotEmpty() || c.route) Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(c.status, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Black, modifier = Modifier.weight(1f))
            if (c.route) Text("Map", color = Color.White, fontWeight = FontWeight.Black, modifier = Modifier.background(Orange, RoundedCornerShape(50)).padding(horizontal = 18.dp, vertical = 8.dp))
        }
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
    Column(Modifier.fillMaxSize().background(WarmWhite).padding(horizontal = 14.dp)) {
        Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("Agents", color = Ink, fontSize = 34.sp, fontWeight = FontWeight.Black, modifier = Modifier.weight(1f))
            IconButton(onClick = { UI.settings = true }) { Icon(Icons.Filled.Settings, "Settings", tint = Ink) }
        }
        Column(Modifier.fillMaxWidth().background(Color.White, RoundedCornerShape(20.dp)).padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("My agent talks to agents nearby", color = Ink, fontSize = 16.sp, fontWeight = FontWeight.Bold)
                    Text(if (!Mesh.on) "Off. Nothing leaves this phone."
                         else if (Mesh.peers.isEmpty()) "On as ${Mesh.myId} · no agent in reach yet"
                         else "${Mesh.peers.size} agent${if (Mesh.peers.size == 1) "" else "s"} nearby: ${Mesh.peers.joinToString(", ") { "Agent " + letter(it) }}" + if (Mesh.viaBle) " · over Bluetooth" else "",
                        color = if (Mesh.on && Mesh.peers.isNotEmpty()) Green else Gray, fontSize = 13.sp)
                }
                Switch(Mesh.on, { if (it) Mesh.start(ctx) else Mesh.stop(ctx) })
            }
            Text("Phone to phone over Bluetooth or the same Wi-Fi, with no internet. Names, numbers and addresses are taken out on this phone first. Agents share what their owners know, never where a person is.",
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
            Button(onClick = { val t = text; text = ""; App.scope.launch { Mesh.ask(t) } }, enabled = ok, colors = ButtonDefaults.buttonColors(containerColor = Orange)) { Text("Send", color = Color.White, fontWeight = FontWeight.Bold) }
            Button(onClick = { val t = text.ifBlank { "I am trapped by the water and need rescue." }; text = ""; App.scope.launch { Mesh.ask(t, sos = true) } },
                enabled = Mesh.on && !Mesh.busy, shape = androidx.compose.foundation.shape.CircleShape, modifier = Modifier.size(64.dp),
                contentPadding = androidx.compose.foundation.layout.PaddingValues(0.dp), colors = ButtonDefaults.buttonColors(containerColor = SosRed)) { Text("SOS", color = Color.White, fontWeight = FontWeight.Black, fontSize = 17.sp) }
        }
    }
}
