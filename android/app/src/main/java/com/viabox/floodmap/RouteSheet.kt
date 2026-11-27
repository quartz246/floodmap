package com.viabox.floodmap

import android.content.Intent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Directions
import androidx.compose.material.icons.filled.House
import androidx.compose.material.icons.filled.OpenInNew
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** A -> B directions that avoid flooding, computed on the phone (works in airplane mode). */
@Composable
fun RouteSheet(onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    val ctx = LocalContext.current
    var from by remember { mutableStateOf<SearchItem?>(null) }
    var to by remember { mutableStateOf<SearchItem?>(null) }
    var editing by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var results by remember { mutableStateOf<List<SearchItem>>(emptyList()) }
    var mode by remember { mutableStateOf(RouteMode.drive) }
    LaunchedEffect(query) {
        delay(150)
        results = Router.find(query)
        // Online, a typed full street address the saved index does not have goes to the US Census geocoder (free, no key).
        if (results.isEmpty() && Store.online && query.trim().length >= 8 && query.any { it.isDigit() }) Live.censusGeocode(query)?.let { results = listOf(it) }
    }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxWidth(0.96f).fillMaxHeight(0.9f).clip(RoundedCornerShape(20.dp)).background(Color(0xFF121212)).padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Directions", fontSize = 24.sp, fontWeight = FontWeight.Bold, color = Color.White, modifier = Modifier.weight(1f))
                TextButton(onClick = onDismiss) { Text("Done", fontSize = 17.sp) }
            }
            Endpoint("From", from?.name ?: Store.spotLabel) { editing = "from"; query = "" }
            Endpoint("To", to?.name ?: "Choose a destination") { editing = "to"; query = "" }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                RouteMode.entries.forEach { m -> Text(m.label, color = Color.White, fontWeight = if (m == mode) FontWeight.Bold else FontWeight.Normal,
                    modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(if (m == mode) Accent else Color(0xFF2C2C2E)).clickable { mode = m }.padding(horizontal = 16.dp, vertical = 8.dp)) }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Column(Modifier.weight(1f)) { BigButton("Safe route", Icons.Filled.Directions) {
                    val t = to ?: return@BigButton
                    val f = from ?: Store.point?.let { SearchItem(Store.spotLabel, "spot", it) } ?: return@BigButton
                    scope.launch { Router.route(f.p, f.name, t.p, t.name, mode) }
                } }
                Column(Modifier.weight(1f)) { BigButton("Nearest shelter", Icons.Filled.House, Color(0xFF1E8E3E)) {
                    val p = from?.p ?: Store.point ?: return@BigButton
                    scope.launch { Router.routeToNearestShelter(p, from?.name ?: Store.spotLabel, mode) }
                } }
            }
            LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                val e = editing
                if (e != null) {
                    item {
                        OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(), placeholder = { Text("Address, place, street, or lat,lon") }, singleLine = true)
                    }
                    if (e == "from") Store.point?.let { p -> item { PickRow(Icons.Filled.Directions, "Current spot: ${Store.spotLabel}") { from = SearchItem(Store.spotLabel, "spot", p); editing = null } } }
                    items(results, key = { it.id }) { r ->
                        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable { if (e == "from") from = r else to = r; editing = null; query = ""; results = emptyList() }.padding(8.dp)) {
                            Text(r.name, color = Color.White, fontWeight = FontWeight.SemiBold); Text(r.kind, color = Secondary, fontSize = 12.sp)
                        }
                    }
                    if (query.isNotEmpty() && results.isEmpty()) item { Text("No match on the saved maps.", color = Secondary) }
                }
                if (Router.busy) item { Row(verticalAlignment = Alignment.CenterVertically) { CircularProgressIndicator(); Text("  Finding a route around flooded roads…", color = Color.White) } }
                Router.lastError?.let { item { Text(it, color = Color(0xFFFF9F0A)) } }
                Router.current?.let { r ->
                    item {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("Route to ${r.toName}", color = Secondary, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                            Text(r.summary, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 18.sp)
                            if (r.note.isNotEmpty()) Text("⚠ ${r.note}", color = Color(0xFFFF9F0A))
                            Text("Computed on this phone in ${r.ms} ms", color = Secondary, fontSize = 12.sp)
                            if (Store.online) {
                                BigButton("Open in Google Maps", Icons.Filled.OpenInNew) { ctx.startActivity(Intent(Intent.ACTION_VIEW, r.googleURL).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                                Text(if (r.divergences > 0) "Google gets ${r.handoffWaypoints.size} waypoints where this route turns away from the direct way (${r.divergences} detour${if (r.divergences == 1) "" else "s"}). Its routing may still differ between them."
                                else "Google gets the safe route's streets as waypoints. Its routing may still differ.", color = Secondary, fontSize = 12.sp)
                            } else Text("Offline: follow the steps below. Google Maps hand-off needs a connection.", color = Secondary, fontSize = 12.sp)
                            Text("TURN BY TURN", color = Secondary, fontWeight = FontWeight.Bold, fontSize = 12.sp, modifier = Modifier.padding(top = 6.dp))
                        }
                    }
                    items(r.steps) { s ->
                        Row(Modifier.fillMaxWidth()) { Text(s.text, color = Color.White, modifier = Modifier.weight(1f)); if (s.meters > 0) Text(Geo.miles(s.meters), color = Secondary) }
                    }
                }
                item {
                    Text("Road map © OpenStreetMap contributors, ODbL. Routes avoid FEMA flood zones and roads below the latest gauge water level; they cannot see closures, debris or water that no gauge reports. Never drive into water.",
                        color = Secondary, fontSize = 12.sp, modifier = Modifier.padding(top = 8.dp))
                }
            }
        }
    }
}

@Composable
private fun Endpoint(label: String, value: String, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(CardBg).clickable(onClick = onClick).padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, color = Secondary, fontWeight = FontWeight.Bold, modifier = Modifier.width(56.dp))
        Text(value, color = Color.White, fontSize = 17.sp, maxLines = 1)
    }
}
