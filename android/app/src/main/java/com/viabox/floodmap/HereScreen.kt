package com.viabox.floodmap

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Directions
import androidx.compose.material.icons.filled.House
import androidx.compose.material.icons.filled.LocationOff
import androidx.compose.material.icons.filled.LocationOn
import androidx.compose.material.icons.filled.MyLocation
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.Terrain
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.Water
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

object Palette {
    fun risk(r: Risk): Color = when (r) {
        Risk.high_coastal -> Color(0.60f, 0.30f, 1.00f)
        Risk.floodway -> Color(0.05f, 0.30f, 1.00f)
        Risk.high -> Color(0.20f, 0.55f, 1.00f)
        Risk.moderate -> Color(1.00f, 0.70f, 0.10f)
        Risk.minimal -> Color(0.6f, 0.6f, 0.6f)
        Risk.undetermined -> Color(0.5f, 0.5f, 0.5f)
        Risk.water -> Color(0.1f, 0.3f, 0.5f)
    }
    fun category(c: FloodCategory): Color = when (c) {
        FloodCategory.major -> Color(0.78f, 0.25f, 1.0f)
        FloodCategory.moderate -> Color(1.0f, 0.2f, 0.2f)
        FloodCategory.minor -> Color(1.0f, 0.55f, 0.0f)
        FloodCategory.action -> Color(1.0f, 0.85f, 0.0f)
        FloodCategory.none -> Color(0.2f, 0.8f, 0.3f)
        FloodCategory.unknown -> Color(0.6f, 0.6f, 0.6f)
    }
}

val Secondary = Color(0xFF98989F)

@Composable
fun Card(modifier: Modifier = Modifier, border: Color? = null, bg: Color = CardBg, content: @Composable () -> Unit) {
    var m = modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(bg)
    if (border != null) m = m.border(BorderStroke(3.dp, border), RoundedCornerShape(16.dp))
    Column(m.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) { content() }
}

@Composable
fun BigButton(text: String, icon: androidx.compose.ui.graphics.vector.ImageVector? = null, color: Color = Accent, onClick: () -> Unit) {
    Button(onClick = onClick, modifier = Modifier.fillMaxWidth().height(56.dp), shape = RoundedCornerShape(14.dp), colors = ButtonDefaults.buttonColors(containerColor = color)) {
        if (icon != null) { Icon(icon, null); Spacer(Modifier.width(8.dp)) }
        Text(text, fontSize = 18.sp, fontWeight = FontWeight.Bold, color = Color.White)
    }
}

@Composable
fun HereScreen(requestLocation: () -> Unit) {
    val r = Store.report
    val p = Store.point
    val list = rememberLazyListState()
    val scope = rememberCoroutineScope()
    LaunchedEffect(r?.label, UI.scrollPerson) {
        if (UI.scrollPerson && r != null) { delay(600); list.animateScrollToItem(3); flog.notice("[Flood] demo scrolled to water-vs-person"); UI.scrollPerson = false }
    }
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 14.dp), state = list, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Spacer(Modifier.height(2.dp)) }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (Store.spot is Spot.Gps && Store.gpsCoord == null && (!Store.hasLocationPermission || Store.gpsDenied)) LocationCard(requestLocation)
                PlaceButton()
                if (p != null && CloudStore.places.none { Geo.dist(it.point, p) < 30 }) {
                    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(CardBg).clickable { CloudStore.save(Store.spotLabel, p) }.padding(12.dp),
                        horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Filled.Star, null, tint = Color.White); Spacer(Modifier.width(8.dp))
                        Text("Save this place (keeps its county map offline)", fontWeight = FontWeight.SemiBold, color = Color.White)
                    }
                }
            }
        }
        if (r != null) {
            item { Column(verticalArrangement = Arrangement.spacedBy(12.dp)) { ZoneCard(r); Store.alertsHere.forEach { AlertCard(it) } } }
            item { WaterCard(r) }
            val sh = Store.nearestShelters(1).firstOrNull()
            if (sh != null) item {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    ShelterRow(sh.first, sh.second, r.point)
                    BigButton("Safe route there (avoids flooded roads)", Icons.Filled.Directions) {
                        UI.tab = 1
                        scope.launch { Router.route(r.point, Store.spotLabel, sh.first.pt, sh.first.title, RouteMode.drive) }
                    }
                }
            }
        } else if (Store.point != null || Store.hasLocationPermission) {
            item { Card { Text(if (Store.point == null) "Finding your location…" else "Loading the saved flood map…", fontSize = 20.sp, color = Color.White) } }
        }
        item { Text(Flood.disclaimer, fontSize = 13.sp, color = Secondary, modifier = Modifier.padding(bottom = 16.dp)) }
    }
}

@Composable
fun LocationCard(requestLocation: () -> Unit) {
    Card {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.LocationOff, null, tint = Color.White); Spacer(Modifier.width(8.dp))
            Text("Flood Map can use your location", fontSize = 20.sp, fontWeight = FontWeight.Bold, color = Color.White)
        }
        Text("Your location stays on this phone. Demo places below keep working either way.", color = Secondary)
        BigButton("Use my location", Icons.Filled.MyLocation) { requestLocation(); Store.setSpot(Spot.Gps) }
    }
}

@Composable
fun PlaceButton() {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(CardBg).clickable { UI.picking = true }.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(if (Store.isSimulated) Icons.Filled.LocationOn else Icons.Filled.MyLocation, null, tint = Color.White, modifier = Modifier.size(28.dp))
        Spacer(Modifier.width(10.dp))
        Column(Modifier.weight(1f)) {
            Text(Store.spotLabel, fontSize = 19.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(Store.currentRegion?.name ?: (if (Store.point == null) "Tap to choose a place" else "Outside the offline pack areas"), color = Secondary, fontSize = 14.sp)
        }
        Text("Change", fontWeight = FontWeight.SemiBold, color = Color.White, modifier = Modifier.clip(CircleShape).background(Accent).padding(horizontal = 14.dp, vertical = 9.dp))
    }
}

@Composable
fun ZoneCard(r: FloodReport) {
    val risk = r.risk
    val color = risk?.let { Palette.risk(it) } ?: Color.Gray
    Card(border = color) {
        Text(if (risk == null) (if (r.region == null) "NO OFFLINE DATA HERE" else "NO FEMA ZONE") else risk.title, fontSize = 30.sp, fontWeight = FontWeight.Black, color = color, lineHeight = 32.sp)
        r.zone?.let { Text("FEMA flood zone ${it.zone}", fontSize = 22.sp, fontWeight = FontWeight.Bold, color = Color.White) }
        Text(Flood.zoneMeaning(r.zone), fontSize = 18.sp, color = Color.White)
        r.ground?.let { g ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.Terrain, null, tint = Color.White, modifier = Modifier.size(20.dp)); Spacer(Modifier.width(6.dp))
                Text("Ground ${fmt(g.ft, 1)} ft above sea level (NAVD88)", fontWeight = FontWeight.SemiBold, color = Color.White, fontSize = 16.sp)
            }
            Text("${g.source}; ${g.note}", fontSize = 13.sp, color = Secondary)
            g.updatedFrom?.let { Text("Updated online: 1 m lidar replaced the offline grid (${fmt(it, 1)} ft)", fontSize = 13.sp, color = Color.Yellow, fontWeight = FontWeight.SemiBold) }
        }
        r.bfe?.let { b ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.Water, null, tint = Color.White, modifier = Modifier.size(20.dp)); Spacer(Modifier.width(6.dp))
                Text("100-year flood level ${fmt(b.ft, 1)} ft", fontWeight = FontWeight.SemiBold, color = Color.White, fontSize = 16.sp)
            }
            Text(b.method, fontSize = 13.sp, color = Secondary)
        }
        Text("Source: ${r.zonesSource} · fetched ${r.zonesFetched?.let { When.short(it) } ?: "?"} · map data, not live", fontSize = 12.sp, color = Secondary)
    }
}

@Composable
fun AlertCard(a: NWSAlert) {
    var open by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Warn.copy(alpha = 0.85f)).clickable { open = !open }.padding(14.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.Warning, null, tint = Color.White); Spacer(Modifier.width(6.dp))
            Text(a.event.uppercase(), fontSize = 19.sp, fontWeight = FontWeight.Black, color = Color.White)
        }
        a.endDate?.let { Text("Until ${When.short(it)} · ${a.sender}", fontWeight = FontWeight.SemiBold, color = Color.White) }
        Text(a.area, color = Color.White, maxLines = if (open) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
        if (open) {
            Text(a.description, color = Color.White)
            if (a.instruction.isNotEmpty()) Text(a.instruction, color = Color.White, fontWeight = FontWeight.SemiBold)
        }
        Text(if (open) "Show less" else "Read the full alert", fontWeight = FontWeight.Bold, color = Color.White, textDecoration = TextDecoration.Underline)
    }
}

@Composable
fun ShelterRow(s: Shelter, meters: Double, from: Pt) {
    Card {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.House, null, tint = if (s.open) Color(0xFF30D158) else Color.Gray, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp))
            Text(if (s.open) "OPEN SHELTER" else "DESIGNATED SHELTER · NOT REPORTED OPEN", fontSize = 12.sp, fontWeight = FontWeight.Black, color = if (s.open) Color(0xFF30D158) else Secondary)
        }
        Text(s.title, fontSize = 19.sp, fontWeight = FontWeight.Bold, color = Color.White)
        Text("${Geo.miles(meters)} away (straight line) ${Geo.bearing(from, s.pt)} · ${s.addressLine}", color = Color.White, fontSize = 15.sp)
        if (s.inFloodplain) Text("⚠ FEMA lists this site in a flood or surge area", color = Color(0xFFFF9F0A), fontWeight = FontWeight.SemiBold)
        else if (s.inHighRiskZone) Text("⚠ This site is in FEMA flood zone ${s.fld_zone ?: ""} (high risk)", color = Color(0xFFFF9F0A), fontWeight = FontWeight.SemiBold)
    }
}

// MARK: - Place picker (GPS, saved places or demo presets)

@Composable
fun PlacePicker(onDismiss: () -> Unit, requestLocation: () -> Unit) {
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxWidth(0.94f).clip(RoundedCornerShape(20.dp)).background(Color(0xFF121212)).padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Check a place", fontSize = 24.sp, fontWeight = FontWeight.Bold, color = Color.White, modifier = Modifier.weight(1f))
                TextButton(onClick = onDismiss) { Text("Done", fontSize = 17.sp) }
            }
            PickRow(Icons.Filled.MyLocation, if (Store.hasLocationPermission) "My location (GPS)" else "Use my location") {
                if (!Store.hasLocationPermission) requestLocation()
                Store.setSpot(Spot.Gps); onDismiss()
            }
            if (CloudStore.places.isNotEmpty()) {
                Text("SAVED PLACES", color = Secondary, fontSize = 12.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 10.dp))
                for (sp in CloudStore.places.toList()) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Box1(Modifier.weight(1f)) { PickRow(Icons.Filled.Star, sp.name) { Store.setSpot(Spot.Pinned(sp.point)); onDismiss() } }
                        TextButton(onClick = { CloudStore.remove(sp) }) { Text("Remove", color = Warn) }
                    }
                }
            }
            Text("DEMO PLACES (SIMULATED LOCATION)", color = Secondary, fontSize = 12.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 10.dp))
            for (pr in Store.presets) {
                val cur = (Store.spot as? Spot.PresetSpot)?.p?.id == pr.id
                PickRow(Icons.Filled.LocationOn, pr.name + if (cur) "  ✓" else "") { Store.setSpot(Spot.PresetSpot(pr)); onDismiss() }
            }
            HorizontalDivider(Modifier.padding(vertical = 8.dp))
            Text("Tip: long-press anywhere on the Map to check that spot.", color = Secondary, fontSize = 14.sp)
        }
    }
}

@Composable
private fun Box1(modifier: Modifier, content: @Composable () -> Unit) { Column(modifier) { content() } }

@Composable
fun PickRow(icon: androidx.compose.ui.graphics.vector.ImageVector, text: String, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).clickable(onClick = onClick).padding(vertical = 12.dp, horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, tint = Accent); Spacer(Modifier.width(10.dp))
        Text(text, fontSize = 17.sp, color = Color.White)
    }
}
