package com.viabox.floodmap

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** Live tab: every feed with its "as of" time and origin (live / saved on phone / pack snapshot). */
@Composable
fun LiveScreen() {
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 14.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Spacer(Modifier.height(4.dp)); Text("Live data", fontSize = 28.sp, fontWeight = FontWeight.Bold, color = Color.White) }
        item {
            Card {
                Text(if (Store.online) "Online: feeds refresh every 10 minutes while the app is open." else "Offline: showing the newest data saved on this phone.", color = Color.White, fontWeight = FontWeight.SemiBold)
                Live.lastRefresh?.let { Text("${Live.lastResult} · ${When.short(it)}", color = Secondary, fontSize = 13.sp) }
                if (Store.online) BigButton("Refresh now") { Live.refreshAll(Store, "button") }
            }
        }
        item {
            Card {
                Text("DATA AGES", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                Store.ages.forEach { a ->
                    Text(a.what, color = Color.White, fontWeight = FontWeight.SemiBold)
                    Text("${a.date?.let { "${When.short(it)} (${When.age(it)})" } ?: "unknown"} · ${a.origin}", color = Secondary, fontSize = 13.sp)
                }
            }
        }
        item {
            Card {
                Text("NWS ALERTS (NJ + PA)", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                val all = Store.activeAlerts
                if (all.isEmpty()) Text("No active alerts in the saved data.", color = Color.White)
                all.take(12).forEach { a ->
                    Column {
                        Text(a.event, color = if (a.isFlood) Warn else Color.White, fontWeight = FontWeight.Bold)
                        Text(a.area, color = Color.White, fontSize = 13.sp, maxLines = 2)
                        Text("${a.sender} · until ${a.endDate?.let { When.short(it) } ?: "?"}", color = Secondary, fontSize = 12.sp)
                    }
                }
            }
        }
        item {
            Card {
                Text("GAUGES NEAR THIS SPOT", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                val gs = Store.report?.gauges ?: emptyList()
                if (gs.isEmpty()) Text("No gauges near this spot.", color = Color.White)
                gs.forEach { n ->
                    val g = n.gauge; val cat = g.worst
                    Column {
                        Text(g.name, color = Color.White, fontWeight = FontWeight.Bold)
                        Text("${Geo.miles(n.meters)} away · ${cat.label}", color = Palette.category(cat), fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                        g.latest?.let { o -> Text("Now ${fmt(o.v, 1)} ft gauge stage (${o.date?.let { When.age(it) } ?: o.t})", color = Color.White, fontSize = 14.sp) }
                        g.crest()?.let { c -> Text("Forecast crest ${fmt(c.v, 1)} ft (${c.date?.let { When.short(it) } ?: c.t})", color = Color.White, fontSize = 14.sp) }
                    }
                }
            }
        }
        item {
            Card {
                Text("SHELTERS", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                val open = Store.shelters?.value?.open_now ?: 0
                Text(if (open > 0) "$open shelters reported OPEN by FEMA in the demo areas." else "FEMA reports no open shelters in the demo areas. Buildings below are designated shelters, not confirmed open: check local news or call 211.", color = Color.White)
                Store.nearestShelters(6).forEach { (s, m) ->
                    Column {
                        Text(s.title, color = if (s.open) Color(0xFF30D158) else Color.White, fontWeight = FontWeight.Bold)
                        Text("${Geo.miles(m)} · ${s.addressLine}", color = Secondary, fontSize = 13.sp)
                        if (s.inFloodplain) Text("In a FEMA flood / surge area", color = Color(0xFFFF9F0A), fontWeight = FontWeight.Bold, fontSize = 12.sp)
                    }
                }
            }
        }
        item {
            Card {
                Text("OFFLINE MAPS ON THIS PHONE", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                Store.manifest?.let { m -> Text("Built in: ${m.files.size} files, ${fmt(m.total_mb, 1)} MB · ${m.regions.joinToString(", ") { it.name }}; OSM basemap for the US + 4 counties", color = Color.White, fontSize = 14.sp) }
                if (PackManager.installed.isEmpty()) Text("No extra county packs downloaded. The 4 built-in areas and their road maps work offline.", color = Color.White, fontSize = 14.sp)
                PackManager.installed.values.forEach { m -> Text("${m.name} · v${m.version} · ${m.total_bytes / 1024} KB · built ${m.built_at.take(10)}", color = Color.White, fontSize = 14.sp) }
                if (PackManager.downloading.isNotEmpty()) Text("Downloading: ${PackManager.downloading.joinToString()}", color = Accent)
                if (PackManager.lastNote.isNotEmpty()) Text(PackManager.lastNote, color = Secondary, fontSize = 12.sp)
                if (Store.online) BigButton("Download all 4 county packs (sha256-checked)") { Counties.list.forEach { c -> App.scope.launchEnsure(c.fips) } }
            }
        }
        item {
            Card {
                Text("WHAT TO DO", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                Store.guidance?.let { g -> g.all.forEach { Text("• $it", color = Color.White, fontSize = 15.sp) }; Text(g.source, color = Secondary, fontSize = 12.sp) }
            }
        }
        item {
            Card {
                Text("SOURCES", color = Secondary, fontWeight = FontWeight.Black, fontSize = 12.sp)
                Text("Flood zones + BFE lines: FEMA National Flood Hazard Layer", color = Color.White, fontSize = 14.sp)
                Text("Ground: USGS 3D Elevation Program (EPQS point query when online)", color = Color.White, fontSize = 14.sp)
                Text("Alerts: NWS api.weather.gov · Gauges: NOAA NWPS · Tides: NOAA CO-OPS", color = Color.White, fontSize = 14.sp)
                Text("Shelters: FEMA ESF#6 Shelter System · Base map: ${Basemap.attribution} · Address search online: US Census geocoder", color = Color.White, fontSize = 14.sp)
            }
            Spacer(Modifier.height(20.dp))
        }
    }
}

fun CoroutineScope.launchEnsure(fips: String) = launch { PackManager.ensure(fips, "button") }
