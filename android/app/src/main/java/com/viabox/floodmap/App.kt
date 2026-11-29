package com.viabox.floodmap

import android.app.Application
import android.content.Intent
import android.speech.tts.TextToSpeech
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.maplibre.android.MapLibre
import java.util.Locale

class FloodMapApp : Application() {
    override fun onCreate() {
        super.onCreate()
        val t0 = System.currentTimeMillis()
        val pi = packageManager.getPackageInfo(packageName, 0)
        flog.notice("[Flood] launch version ${pi.versionName} build ${pi.longVersionCode} (Android ${android.os.Build.VERSION.RELEASE}, ${android.os.Build.MODEL})")
        Pack.ctx = this
        Store.ctx = this
        MapLibre.getInstance(this)
        Cloud.configure(this)
        CloudStore.init()
        PackManager.init()
        Store.init(this)
        Speaker.init(this)
        App.scope.launch { Basemap.prepare() }
        App.scope.launch { Assistant.checkNano() }
        flog.notice("[Flood] app ready in ${When.ms(t0)} ms")
    }
}

object App {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
}

/** UI state the launch extras can drive. */
object UI {
    var tab by mutableStateOf(0)
    var picking by mutableStateOf(false)
    var directions by mutableStateOf(false)
    var mapZoom by mutableStateOf<Double?>(null)
    var mapRecenter by mutableStateOf(0)
    var scrollPerson by mutableStateOf(false)
    var speak by mutableStateOf(false)
    var askMode by mutableStateOf(AskMode.auto)
    /** Settings is opened from the gear on the Agents tab. */
    var settings by mutableStateOf(false)
}

/** Spoken answers (Android TextToSpeech; offline voices work in airplane mode). */
object Speaker {
    private var tts: TextToSpeech? = null
    private var ready = false
    fun init(app: Application) {
        tts = TextToSpeech(app) { st -> ready = st == TextToSpeech.SUCCESS; if (ready) tts?.language = Locale.US }
    }
    fun say(text: String) { if (ready) { tts?.speak(text, TextToSpeech.QUEUE_FLUSH, null, "flood"); flog.notice("[Flood] speak chars=${text.length}") } }
    fun stop() { tts?.stop() }
}

// MARK: - Launch extras for hands-free demos and tests (adb shell am start ... --es FLOOD_DEMO_PLACE hoboken)
// Mirrors the iPhone's FLOOD_DEMO_* environment flags.

object Demo {
    private var ran = false

    fun run(i: Intent?) {
        val ex = i?.extras ?: return
        val keys = ex.keySet().filter { it.startsWith("FLOOD_DEMO_") }.sorted()
        if (keys.isEmpty()) return
        fun s(k: String): String? = ex.get(k)?.toString()?.takeIf { it.isNotEmpty() }
        flog.notice("[Flood] demo flags ${keys.joinToString(" ") { if ("PASSWORD" in it || "EMAIL" in it) "$it=(set)" else "$it=${s(it) ?: ""}" }}")
        ran = true
        App.scope.launch {
            withContext(Dispatchers.Main) {
                s("FLOOD_DEMO_PLACE")?.lowercase()?.let { p ->
                    val pr = Store.presets.firstOrNull { it.id == p }
                    if (pr != null) Store.chooseSpot(Spot.PresetSpot(pr))
                    else flog.error("[Flood] demo place $p unknown; presets: ${Store.presets.joinToString(",") { it.id }}")
                }
                mapOf("100yr" to ScenarioKind.base, "100-yr" to ScenarioKind.base, "base" to ScenarioKind.base, "forecast" to ScenarioKind.forecast,
                    "now" to ScenarioKind.now, "record" to ScenarioKind.record)[s("FLOOD_DEMO_SCENARIO")?.lowercase()]?.let { Store.scenario = it }
                s("FLOOD_DEMO_ZOOM")?.toDoubleOrNull()?.let { UI.mapZoom = it }
                if (s("FLOOD_DEMO_SCROLL")?.lowercase() == "person") UI.scrollPerson = true
                UI.speak = s("FLOOD_DEMO_SPEAK") == "1"
                s("FLOOD_DEMO_ASKMODE")?.let { m -> AskMode.entries.firstOrNull { it.name == m.lowercase() }?.let { UI.askMode = it } }
            }
            val tab = mapOf("here" to 0, "map" to 1, "ask" to 2, "live" to 3, "agents" to 4)[s("FLOOD_DEMO_TAB")?.lowercase() ?: ""]
            val asks = s("FLOOD_DEMO_ASKS")?.split("|")?.map { it.trim() }?.filter { it.isNotEmpty() } ?: listOfNotNull(s("FLOOD_DEMO_ASK"))
            withContext(Dispatchers.Main) { if (tab != null) UI.tab = tab else if (asks.isNotEmpty()) UI.tab = 2 }
            if (s("FLOOD_DEMO_REFRESH") == "1") Live.refreshAll(Store, "demo flag")
            val routeShelter = s("FLOOD_DEMO_ROUTE") == "1"
            val routeTo = s("FLOOD_DEMO_ROUTE_TO")
            if (routeShelter || routeTo != null) {
                if (tab == null) withContext(Dispatchers.Main) { UI.tab = 1 }
                delay(1500)
                val mode = RouteMode.of(s("FLOOD_DEMO_ROUTE_MODE") ?: "drive")
                var start: SearchItem? = Store.point?.let { SearchItem(Store.spotLabel, "spot", it) }
                s("FLOOD_DEMO_ROUTE_FROM")?.let { start = Router.resolve(it) }
                val st = start
                if (st != null) {
                    val dest = routeTo?.let { Router.resolve(it) }
                    if (dest != null) Router.route(st.p, st.name, dest.p, dest.name, mode)
                    else if (routeShelter) Router.routeToNearestShelter(st.p, st.name, mode)
                    else flog.error("[Flood] demo route: destination '${routeTo ?: ""}' not found")
                } else flog.error("[Flood] demo route: no start point")
            }
            // Agents: FLOOD_DEMO_MESH=1 switches the agent on; _MESH_POST="a|b" are the owner's reports; _MESH_ASK / _MESH_SOS
            // are sent once an agent is in reach (or after 20 s); _MESH_PACE and _MESH_ROUTE as on the iPhone;
            // FLOOD_DEMO_AGENT_ANSWERS=0|1 sets "my agent may answer others"; FLOOD_DEMO_SETTINGS=1 opens Settings.
            if (s("FLOOD_DEMO_FIREBASE_CHECK") == "1") { withContext(Dispatchers.Main) { UI.tab = 4; UI.settings = true }; delay(3000); FirebaseCheck.run() }
            s("FLOOD_DEMO_AGENT_ANSWERS")?.let { Mesh.setShare(Store.ctx, it != "0") }
            if (s("FLOOD_DEMO_SETTINGS") == "1") withContext(Dispatchers.Main) { UI.tab = 4; UI.settings = true }
            if (s("FLOOD_DEMO_MESH") == "1") {
                withContext(Dispatchers.Main) { if (tab == null) UI.tab = 4; Mesh.start(Store.ctx) }
                s("FLOOD_DEMO_MESH_PACE")?.toDoubleOrNull()?.let { Mesh.pace = it }
                Mesh.showRoute = s("FLOOD_DEMO_MESH_ROUTE") == "1"
                delay(1500)
                for (p in s("FLOOD_DEMO_MESH_POST")?.split("|")?.map { it.trim() }?.filter { it.isNotEmpty() } ?: emptyList()) { Mesh.post(p); delay(1500) }
                val need = s("FLOOD_DEMO_MESH_ASK"); val sos = s("FLOOD_DEMO_MESH_SOS")
                if (need != null || sos != null) {
                    for (k in 0 until 100) { if (Mesh.peers.isNotEmpty()) break; delay(200) }
                    delay(2000)
                    need?.let { Mesh.ask(it) }
                    sos?.let { delay(if (need != null) 30_000 else 0); Mesh.ask(it, sos = true) }
                }
            }
            if (asks.isEmpty()) return@launch
            delay(2000)
            // Wait (up to 15 s) for the spot's region to finish loading, so the first answer has the zone.
            for (k in 0 until 75) { if (Store.loading.isEmpty() && Store.report?.region != null && Store.regionData.containsKey(Store.report?.region?.id)) break; delay(200) }
            for (q in asks) AskModel.ask(q, UI.askMode, UI.speak)
            flog.notice("[Flood] demo asks done n=${asks.size}")
        }
    }
}
