package com.viabox.floodmap

import android.content.Intent
import android.graphics.PointF
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Directions
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.LocationOn
import androidx.compose.material.icons.filled.MyLocation
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.maplibre.android.camera.CameraPosition
import org.maplibre.android.camera.CameraUpdateFactory
import org.maplibre.android.geometry.LatLng
import org.maplibre.android.geometry.LatLngBounds
import org.maplibre.android.maps.MapLibreMap
import org.maplibre.android.maps.MapView
import org.maplibre.android.maps.Style
import org.maplibre.android.style.layers.Layer
import org.maplibre.android.style.layers.Property
import org.maplibre.android.style.layers.PropertyFactory
import org.maplibre.android.style.sources.GeoJsonSource

enum class ZoneMode(val label: String) { auto("Flood zones: Auto"), fema("FEMA live tiles (USA, online)"), pack("Offline pack zones") }

private class MapHolder { var map: MapLibreMap? = null; var style: Style? = null; var view: MapView? = null; var lastRouteId: RouteResult? = null }

@Composable
fun MapScreen() {
    val ctx = LocalContext.current
    val holder = remember { MapHolder() }
    var styleReady by remember { mutableStateOf(false) }
    var zoom by remember { mutableStateOf(3.0) }
    var zoneMode by remember { mutableStateOf(ZoneMode.auto) }
    var menu by remember { mutableStateOf(false) }
    var gaugeSel by remember { mutableStateOf<Gauge?>(null) }
    var shelterSel by remember { mutableStateOf<Shelter?>(null) }
    val fema = zoneMode == ZoneMode.fema || (zoneMode == ZoneMode.auto && Store.online)
    val lifecycle = LocalLifecycleOwner.current.lifecycle

    LaunchedEffect(Unit) { Store.loadAllRegions() }

    DisposableEffect(lifecycle) {
        val obs = LifecycleEventObserver { _, e ->
            when (e) {
                Lifecycle.Event.ON_START -> holder.view?.onStart()
                Lifecycle.Event.ON_RESUME -> holder.view?.onResume()
                Lifecycle.Event.ON_PAUSE -> holder.view?.onPause()
                Lifecycle.Event.ON_STOP -> holder.view?.onStop()
                else -> {}
            }
        }
        lifecycle.addObserver(obs)
        onDispose { lifecycle.removeObserver(obs); holder.view?.onStop(); holder.view?.onDestroy(); holder.view = null; holder.map = null; holder.style = null }
    }

    var basemapReady by remember { mutableStateOf(Basemap.ready) }
    LaunchedEffect(Unit) { while (!Basemap.ready) kotlinx.coroutines.delay(100); basemapReady = true }
    if (!basemapReady) { Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { Hint("Preparing the offline map…") }; return }
    Box(Modifier.fillMaxSize()) {
        AndroidView(modifier = Modifier.fillMaxSize(), factory = { c ->
            val t0 = System.currentTimeMillis()
            MapView(c).also { mv ->
                holder.view = mv
                mv.onCreate(null); mv.onStart(); mv.onResume()
                mv.getMapAsync { map ->
                    holder.map = map
                    map.uiSettings.isLogoEnabled = false
                    map.uiSettings.isAttributionEnabled = false
                    map.uiSettings.isRotateGesturesEnabled = false
                    val p = Store.report?.point
                    val z = UI.mapZoom ?: if (p == null) 3.0 else 14.0
                    map.cameraPosition = CameraPosition.Builder().target(p?.let { LatLng(it.y, it.x) } ?: LatLng(39.0, -96.5)).zoom(z).build()
                    flog.notice("[Flood] map open zoom=${fmt(z, 1)}")
                    map.setStyle(Style.Builder().fromJson(Basemap.styleJson())) { st ->
                        holder.style = st
                        styleReady = true
                        flog.notice("[Flood] basemap style loaded sources=${st.sources.size} layers=${st.layers.size} in ${When.ms(t0)} ms")
                    }
                    map.addOnCameraIdleListener {
                        zoom = map.cameraPosition.zoom
                        val src = map.cameraPosition.target?.let { t -> if (zoom >= 6) Counties.at(Pt(t.longitude, t.latitude))?.let { "pmtiles(c${it.fips})" } else null } ?: "national"
                        flog.notice("[Flood] map idle zoom=${fmt(zoom, 1)} source=$src")
                    }
                    map.addOnMapLongClickListener { ll -> Store.chooseSpot(Spot.Pinned(Pt(ll.longitude, ll.latitude))); true }
                    map.addOnMapClickListener { ll ->
                        val pt: PointF = map.projection.toScreenLocation(ll)
                        val box = android.graphics.RectF(pt.x - 24, pt.y - 24, pt.x + 24, pt.y + 24)
                        val f = map.queryRenderedFeatures(box, "shelters", "gauges").firstOrNull()
                        if (f != null) {
                            if (f.hasProperty("open")) { val id = f.getNumberProperty("id")?.toLong(); shelterSel = Store.shelters?.value?.shelters?.firstOrNull { it.id == id } }
                            else { val id = f.getStringProperty("id"); gaugeSel = Store.gauges?.value?.gauges?.get(id) }
                            true
                        } else false
                    }
                }
            }
        })

        // Overlays: re-set whenever their data changes.
        val loaded = Store.regions.mapNotNull { Store.regionData[it.id] }
        LaunchedEffect(styleReady, loaded.size) {
            if (!styleReady) return@LaunchedEffect
            val gj = withContext(Dispatchers.Default) {
                val parts = loaded.map { Pack.zonesGeoJson(it) }
                if (parts.isEmpty()) "{\"type\":\"FeatureCollection\",\"features\":[]}"
                else "{\"type\":\"FeatureCollection\",\"features\":[" + parts.map { it.substringAfter("\"features\":[").dropLast(2) }.filter { it.isNotEmpty() }.joinToString(",") + "]}"
            }
            holder.style?.getSourceAs<GeoJsonSource>("zones")?.setGeoJson(gj)
            flog.notice("[Flood] map zones from pack: ${loaded.joinToString(",") { it.region.id }} (${gj.length / 1024} KB GeoJSON)")
        }
        val gs = Store.gauges; val sh = Store.shelters; val na = Store.national
        LaunchedEffect(styleReady, gs, sh, na) {
            val st = holder.style ?: return@LaunchedEffect
            st.getSourceAs<GeoJsonSource>("gauges")?.setGeoJson(Basemap.gauges(gs?.value?.gauges?.values ?: emptyList()))
            st.getSourceAs<GeoJsonSource>("shelters")?.setGeoJson(Basemap.shelters(sh?.value?.shelters ?: emptyList()))
            st.getSourceAs<GeoJsonSource>("natgauges")?.setGeoJson(Basemap.natGauges(na?.value?.gauges ?: emptyList()))
            st.getSourceAs<GeoJsonSource>("natalerts")?.setGeoJson(Basemap.natAlerts(na?.value?.alerts ?: emptyList()))
        }
        val spotPt = Store.report?.point
        LaunchedEffect(styleReady, spotPt) {
            val st = holder.style ?: return@LaunchedEffect
            st.getSourceAs<GeoJsonSource>("pin")?.setGeoJson(Basemap.point(spotPt))
            if (spotPt != null && Router.current == null) holder.map?.animateCamera(CameraUpdateFactory.newLatLngZoom(LatLng(spotPt.y, spotPt.x), maxOf(UI.mapZoom ?: 14.0, holder.map?.cameraPosition?.zoom ?: 0.0)))
        }
        val route = Router.current
        LaunchedEffect(styleReady, route) {
            val st = holder.style ?: return@LaunchedEffect
            st.getSourceAs<GeoJsonSource>("route")?.setGeoJson(Basemap.multiLine(route?.let { listOf(it.points) } ?: emptyList()))
            st.getSourceAs<GeoJsonSource>("risky")?.setGeoJson(Basemap.multiLine(route?.riskySegments ?: emptyList()))
            st.getSourceAs<GeoJsonSource>("blocked")?.setGeoJson(Basemap.multiLine(route?.blockedSegments ?: emptyList()))
            if (route != null && holder.lastRouteId !== route && route.points.size >= 2) {
                holder.lastRouteId = route
                val b = LatLngBounds.Builder(); route.points.forEach { b.include(LatLng(it.y, it.x)) }
                try { holder.map?.animateCamera(CameraUpdateFactory.newLatLngBounds(b.build(), 120, 260, 120, 420)) } catch (_: Exception) {}
                flog.notice("[Flood] map route drawn: ${route.points.size} points, ${route.riskySegments.size} risky segments (${route.blockedSegments.size} maybe flooded)")
            }
        }
        LaunchedEffect(styleReady, fema) {
            val st = holder.style ?: return@LaunchedEffect
            fun vis(id: String, on: Boolean) { st.getLayer(id)?.setProperties(PropertyFactory.visibility(if (on) Property.VISIBLE else Property.NONE)) }
            listOf("fema11", "fema12", "fema13", "fema14").forEach { vis(it, fema) }
            // FEMA's own tiles replace the pack polygons from zoom 11 when online; the pack shows below that and offline.
            st.getLayer("zones-fill")?.let { (it as Layer).setProperties(PropertyFactory.fillOpacity(if (fema) 0.0f else 0.38f)) }
            vis("zones-line", !fema)
            flog.notice("[Flood] map flood zones: ${if (fema) "FEMA NFHL live tiles" else "offline pack"}")
        }
        // "Forecast flooding": the inundation map image for the current/forecast level (blue), per library.
        val inund = remember(gs, styleReady) { Router.inundStates() }
        val ikey = inund.joinToString(",") { "${it.first}-${it.second.source.id}-${it.second.index}" }
        LaunchedEffect(styleReady, ikey) {
            val st = holder.style ?: return@LaunchedEffect
            st.layers.filter { it.id.startsWith("inund-") }.forEach { st.removeLayer(it) }
            st.sources.filter { it.id.startsWith("inund-") }.forEach { st.removeSource(it) }
            var shown = 0
            for ((rid, s) in inund) {
                val b = s.source.imageBbox
                val file = s.imageFile ?: continue
                if (b.size != 4) continue
                val bytes = withContext(Dispatchers.IO) { Pack.bytes(file) } ?: continue
                val bmp = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: continue
                val quad = org.maplibre.android.geometry.LatLngQuad(LatLng(b[3], b[0]), LatLng(b[3], b[2]), LatLng(b[1], b[2]), LatLng(b[1], b[0]))
                val id = "inund-$rid-${s.source.id}"
                st.addSource(org.maplibre.android.style.sources.ImageSource(id, quad, bmp))
                st.addLayerBelow(org.maplibre.android.style.layers.RasterLayer(id, id).withProperties(PropertyFactory.rasterOpacity(0.75f)), "natalerts-fill")
                shown++
            }
            flog.notice("[Flood] maplibre forecast flooding layers=$shown [${inund.joinToString(", ") { "${it.second.source.id}@${it.second.levelText}" }}]")
        }
        LaunchedEffect(UI.mapRecenter) {
            if (UI.mapRecenter > 0) Store.report?.point?.let { holder.map?.animateCamera(CameraUpdateFactory.newLatLngZoom(LatLng(it.y, it.x), 15.0)) }
        }

        // Controls
        Column(Modifier.align(Alignment.TopEnd).padding(10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Box {
                RoundBtn(Icons.Filled.Layers) { menu = true }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    ZoneMode.entries.forEach { m -> DropdownMenuItem(text = { Text((if (m == zoneMode) "✓ " else "   ") + m.label) }, onClick = { zoneMode = m; menu = false }) }
                }
            }
            RoundBtn(Icons.Filled.MyLocation) { UI.mapRecenter++ }
            RoundBtn(Icons.Filled.LocationOn) { UI.picking = true }
            RoundBtn(Icons.Filled.Directions) { UI.directions = true }
        }
        Legend(fema, Modifier.align(Alignment.TopStart).padding(10.dp))

        Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().padding(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            if (route != null) RouteCard(route)
            else if (fema && zoom < 10.5) Hint("Zoom in to a city to see FEMA flood zones")
            else if (!fema && zoom < 9) Hint("Saved flood zones: Philadelphia, Hoboken, Ocean City, Manville. Zoom in.")
            if (Store.loading.isNotEmpty()) Hint("Loading saved flood zones…")
            MapFooter(fema)
        }
    }
    gaugeSel?.let { g -> InfoDialog(g.name, { gaugeSel = null }) { GaugeInfo(g) } }
    shelterSel?.let { s -> InfoDialog(s.title, { shelterSel = null }) { ShelterInfo(s) } }
    @Suppress("UNUSED_EXPRESSION") ctx
}

@Composable
fun RoundBtn(icon: ImageVector, onClick: () -> Unit) {
    Box(Modifier.size(48.dp).clip(CircleShape).background(Color(0xCC1C1C1E)).clickable(onClick = onClick), contentAlignment = Alignment.Center) { Icon(icon, null, tint = Color.White) }
}

@Composable
fun Hint(t: String) {
    Text(t, color = Color.White, fontWeight = FontWeight.SemiBold, modifier = Modifier.clip(RoundedCornerShape(20.dp)).background(Color(0xCC1C1C1E)).padding(horizontal = 14.dp, vertical = 9.dp))
}

@Composable
fun RouteCard(r: RouteResult) {
    val ctx = LocalContext.current
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Color(0xE61C1C1E)).padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(r.summary, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 14.sp, maxLines = 5, overflow = TextOverflow.Ellipsis)
        Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(14.dp).background(Color(0xFF33F2FF))); Text("route", color = Secondary, fontSize = 12.sp)
            if (r.riskySegments.isNotEmpty()) { Box(Modifier.size(14.dp).background(Color(0xFFFF7319))); Text("flood zone / maybe flooded", color = Secondary, fontSize = 12.sp) }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(18.dp), verticalAlignment = Alignment.CenterVertically) {
            if (Store.online) Text("Google Maps", color = Accent, fontWeight = FontWeight.Bold, modifier = Modifier.clickable {
                ctx.startActivity(Intent(Intent.ACTION_VIEW, r.googleURL).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            })
            Text("Steps", color = Accent, fontWeight = FontWeight.Bold, modifier = Modifier.clickable { UI.directions = true })
            Spacer(Modifier.weight(1f))
            Icon(Icons.Filled.Close, "Clear route", tint = Color.White, modifier = Modifier.clickable { Router.clear() })
        }
    }
}

@Composable
fun MapFooter(fema: Boolean) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Color(0xE61C1C1E)).padding(10.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Store.report?.let { r ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(14.dp).clip(CircleShape).background(r.risk?.let { Palette.risk(it) } ?: Color.Gray)); Spacer(Modifier.width(6.dp))
                Text(r.zone?.let { "${Store.spotLabel}: zone ${it.zone}" } ?: "${Store.spotLabel}: no saved zone", color = Color.White, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 15.sp)
            }
        }
        val n = Store.national
        Text(if (n == null) "No US alert data" else "US: ${n.value.alerts.size} flood alert areas, ${n.value.gauges.size} gauges at action+ · as of ${n.fetched?.let { "${When.short(it)} (${When.age(it)})" } ?: "?"} · ${n.origin.label}",
            color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        Text(if (fema) "Flood zones: FEMA NFHL live tiles (zoom 11+)" else "Flood zones: saved pack (FEMA NFHL, downloaded ${Store.report?.zonesFetched?.let { When.short(it) } ?: "Nov 27"})", color = Secondary, fontSize = 12.sp)
        Text("Base: OSM vector map saved on this phone (PMTiles) · ${Basemap.attribution}", color = Secondary, fontSize = 11.sp)
    }
}

@Composable
fun Legend(fema: Boolean, modifier: Modifier) {
    Column(modifier.clip(RoundedCornerShape(10.dp)).background(Color(0xCC1C1C1E)).padding(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        @Composable fun sw(c: Color, t: String) { Row(verticalAlignment = Alignment.CenterVertically) { Box(Modifier.size(14.dp, 10.dp).background(c.copy(alpha = 0.8f))); Spacer(Modifier.width(5.dp)); Text(t, color = Color.White, fontSize = 11.sp) } }
        Text("Forecast flooding", color = Secondary, fontSize = 10.sp, fontWeight = FontWeight.Black)
        sw(Color(40 / 255f, 120 / 255f, 1f), Router.inundNote.ifEmpty { "inundation map (where available)" })
        Text("NWS flood alerts", color = Secondary, fontSize = 10.sp, fontWeight = FontWeight.Black)
        sw(Color(0xFFFF3B30), "Warning"); sw(Color(0xFFFF9E1A), "Advisory"); sw(Color(0xFFFFE633), "Watch")
        Text("Gauges: action→major", color = Secondary, fontSize = 10.sp, fontWeight = FontWeight.Black)
        Row { listOf(FloodCategory.action, FloodCategory.minor, FloodCategory.moderate, FloodCategory.major).forEach { Box(Modifier.padding(end = 3.dp).size(10.dp).clip(CircleShape).background(Palette.category(it))) } }
        Text(if (fema) "FEMA zones (FEMA colors)" else "Saved zones", color = Secondary, fontSize = 10.sp, fontWeight = FontWeight.Black)
        if (fema) { sw(Color(0.45f, 0.85f, 1f), "1% (100-yr)"); sw(Color(1f, 0.8f, 0.6f), "0.2% (500-yr)"); sw(Color(1f, 0.55f, 0.6f), "Floodway (hatched)") }
        else { sw(Palette.risk(Risk.high_coastal), "VE coastal"); sw(Palette.risk(Risk.high), "A / AE high risk"); sw(Palette.risk(Risk.floodway), "Floodway"); sw(Palette.risk(Risk.moderate), "0.2% (500-yr)") }
    }
}

@Composable
fun InfoDialog(title: String, onDismiss: () -> Unit, content: @Composable () -> Unit) {
    Dialog(onDismissRequest = onDismiss) {
        Column(Modifier.clip(RoundedCornerShape(18.dp)).background(Color(0xFF161616)).padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(title, color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            content()
            Text("Close", color = Accent, fontWeight = FontWeight.Bold, modifier = Modifier.align(Alignment.End).clickable(onClick = onDismiss).padding(8.dp))
        }
    }
}

@Composable
fun GaugeInfo(g: Gauge) {
    Text(g.worst.label, color = Palette.category(g.worst), fontSize = 20.sp, fontWeight = FontWeight.Black)
    g.latest?.let { o -> Text("Now ${fmt(o.v, 2)} ft · ${o.date?.let { "${When.short(it)} (${When.age(it)})" } ?: o.t}", color = Color.White) }
    g.crest()?.let { c -> Text("Forecast crest ${fmt(c.v, 1)} ft · ${c.date?.let { When.short(it) } ?: c.t}", color = Color.White) }
    val c = g.categories
    Text("Flood stages (ft): action ${c.action?.let { fmt(it, 1) } ?: "not set"} · minor ${c.minor?.let { fmt(it, 1) } ?: "not set"} · moderate ${c.moderate?.let { fmt(it, 1) } ?: "not set"} · major ${c.major?.let { fmt(it, 1) } ?: "not set"}", color = Secondary, fontSize = 13.sp)
    g.impacts.take(3).forEach { Text("${fmt(it.stage, 1)} ft: ${it.text.take(220)}", color = Color.White, fontSize = 13.sp) }
    Text("NOAA National Water Prediction Service, gauge ${g.lid}. Datum: ${g.datum_method.ifEmpty { "not tied to NAVD88" }}.", color = Secondary, fontSize = 12.sp)
}

@Composable
fun ShelterInfo(s: Shelter) {
    fun yn(v: String?) = when ((v ?: "").trim().uppercase()) { "YES" -> "Yes"; "NO" -> "No"; else -> "Unknown" }
    Text(if (s.open) "OPEN (FEMA shelter system)" else "Designated shelter facility. Not reported open.", color = if (s.open) Color(0xFF30D158) else Secondary, fontWeight = FontWeight.Black)
    Text(s.addressLine, color = Color.White)
    Store.point?.let { f -> Text("${Geo.miles(Geo.dist(f, s.pt))} ${Geo.bearing(f, s.pt)}", color = Color.White) }
    s.capacity?.let { if (it > 0) Text("Evacuation capacity ${it.toInt()}", color = Color.White) }
    Text("Wheelchair accessible: ${yn(s.wheelchair)} · Generator: ${yn(s.generator)}", color = Color.White, fontSize = 14.sp)
    Text("In 100-year floodplain: ${yn(s.fp100)} · In storm-surge area: ${yn(s.surge)}", color = Color.White, fontSize = 14.sp)
    s.fld_zone?.let { Text("FEMA zone at the site (pack map): $it${s.depth100?.let { d -> " · 100-year depth ${Depth.feet(d)}" } ?: ""}", color = if (s.inFloodZone) Color(0xFFFF9F0A) else Color.White, fontSize = 14.sp) }
    Text("Source: FEMA ESF#6 Shelter System (formerly NSS). Only shelters FEMA reports OPEN are taking people. Check local news or call 211 before you go.", color = Secondary, fontSize = 12.sp)
}
