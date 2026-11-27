package com.viabox.floodmap

import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

// MARK: - Road graph (OSM, built per county by tools/build_roads.py; © OpenStreetMap contributors, ODbL).
// Port of ios/FloodMap/Router.swift: same binary files, same edge costs, same penalties, same A*.

class IntBuf(cap: Int = 1024) {
    var a = IntArray(cap); var n = 0
    fun add(v: Int) { if (n == a.size) a = a.copyOf(a.size * 2); a[n++] = v }
    operator fun get(i: Int) = a[i]
    fun toArray(): IntArray = a.copyOf(n)
}

/** Several county graphs merged into one: nodes shared by two packs (same OSM node, same coordinates) are joined,
 *  so a route can cross a county line when both packs are on the phone. */
class RoadGraph {
    lateinit var lat: IntArray; lateinit var lon: IntArray
    lateinit var ea: IntArray; lateinit var eb: IntArray
    lateinit var len: FloatArray
    lateinit var flags: ByteArray; lateinit var cls: ByteArray; lateinit var zone: ByteArray
    lateinit var ground: ShortArray
    lateinit var name: IntArray
    lateinit var gStart: IntArray; lateinit var gCount: IntArray
    lateinit var gLat: IntArray; lateinit var gLon: IntArray
    val names = ArrayList<String>()
    val counties = ArrayList<String>()
    /** First edge index and edge count of each county graph in the merged arrays (inundation libraries index per county). */
    val edgeBase = HashMap<String, Int>()
    val edgeCountOf = HashMap<String, Int>()
    lateinit var adjStart: IntArray; lateinit var adj: IntArray
    private val cell = HashMap<Long, IntBuf>()

    val nodeCount get() = lat.size
    val edgeCount get() = ea.size

    fun pt(n: Int) = Pt(lon[n] / 1e6, lat[n] / 1e6)
    fun flag(e: Int) = flags[e].toInt() and 0xff
    fun cls(e: Int) = cls[e].toInt() and 0xff
    fun zone(e: Int) = zone[e].toInt() and 0xff

    companion object {
        fun cellKey(la: Double, lo: Double): Long = (floor(la / 0.002).toLong() shl 32) or (floor(lo / 0.002).toInt().toLong() and 0xffffffffL)

        fun load(rids: List<String>): RoadGraph? {
            val t0 = System.currentTimeMillis()
            val g = RoadGraph()
            val key = HashMap<Long, Int>()
            val lat = IntBuf(1 shl 16); val lon = IntBuf(1 shl 16)
            val ea = IntBuf(1 shl 16); val eb = IntBuf(1 shl 16); val name = IntBuf(1 shl 16); val gStart = IntBuf(1 shl 16); val gCount = IntBuf(1 shl 16)
            val len = ArrayList<Float>(); val flags = ArrayList<Byte>(); val cls = ArrayList<Byte>(); val zone = ArrayList<Byte>(); val ground = ArrayList<Short>()
            val gLat = IntBuf(1 shl 16); val gLon = IntBuf(1 shl 16)
            for (rid in rids) {
                val d = Pack.bytes("roads_$rid.bin") ?: continue
                if (d.size <= 20 || String(d, 0, 4, Charsets.US_ASCII) != "FMRG") continue
                val nameBase = g.names.size
                val search = Pack.text("search_$rid.json")?.let { try { JSON.parseToJsonElement(it).jsonObject } catch (e: Exception) { null } }
                val n = search?.arr("names")
                if (n != null) for (x in n) g.names.add(x.jsonPrimitive.content) else g.names.add("")
                val b = ByteBuffer.wrap(d).order(ByteOrder.LITTLE_ENDIAN)
                val nN = b.getInt(8); val nE = b.getInt(12); val nG = b.getInt(16)
                var o = 20
                val local = IntArray(nN)
                for (i in 0 until nN) {
                    val la = b.getInt(o); val lo = b.getInt(o + 4); o += 8
                    val k = (la.toLong() shl 32) or (lo.toLong() and 0xffffffffL)
                    val ex = key[k]
                    if (ex != null) local[i] = ex else { val id = lat.n; key[k] = id; local[i] = id; lat.add(la); lon.add(lo) }
                }
                val geomBase = gLat.n
                val eOff = o; val gOff = o + nE * 32
                g.edgeBase[rid] = ea.n
                g.edgeCountOf[rid] = nE
                for (i in 0 until nE) {
                    val q = eOff + i * 32
                    ea.add(local[b.getInt(q)]); eb.add(local[b.getInt(q + 4)])
                    len.add(b.getFloat(q + 8))
                    flags.add(b.get(q + 12)); cls.add(b.get(q + 13)); zone.add(b.get(q + 14))
                    ground.add(b.getShort(q + 16))
                    name.add(b.getInt(q + 20) + nameBase)
                    gStart.add(b.getInt(q + 24) + geomBase)
                    gCount.add(b.getShort(q + 28).toInt() and 0xffff)
                }
                for (i in 0 until nG) { gLat.add(b.getInt(gOff + i * 8)); gLon.add(b.getInt(gOff + i * 8 + 4)) }
                g.counties.add(rid)
            }
            if (g.counties.isEmpty()) return null
            g.lat = lat.toArray(); g.lon = lon.toArray(); g.ea = ea.toArray(); g.eb = eb.toArray()
            g.len = len.toFloatArray(); g.flags = flags.toByteArray(); g.cls = cls.toByteArray(); g.zone = zone.toByteArray(); g.ground = ground.toShortArray()
            g.name = name.toArray(); g.gStart = gStart.toArray(); g.gCount = gCount.toArray(); g.gLat = gLat.toArray(); g.gLon = gLon.toArray()
            // adjacency (CSR), both directions
            val nc = g.nodeCount
            val deg = IntArray(nc + 1)
            for (i in 0 until g.edgeCount) { deg[g.ea[i]]++; deg[g.eb[i]]++ }
            g.adjStart = IntArray(nc + 1)
            for (i in 0 until nc) g.adjStart[i + 1] = g.adjStart[i] + deg[i]
            val fill = g.adjStart.copyOf()
            g.adj = IntArray(g.adjStart[nc])
            for (i in 0 until g.edgeCount) {
                val a = g.ea[i]; val bb = g.eb[i]
                g.adj[fill[a]++] = i; g.adj[fill[bb]++] = i
            }
            for (i in 0 until nc) g.cell.getOrPut(cellKey(g.lat[i] / 1e6, g.lon[i] / 1e6)) { IntBuf(4) }.add(i)
            flog.notice("[Flood] road graph loaded [${rids.joinToString(",")}] ${g.nodeCount} nodes ${g.edgeCount} edges in ${When.ms(t0)} ms")
            return g
        }
    }

    /** Nearest node that has an edge usable in this mode. */
    fun nearest(p: Pt, mode: RouteMode, maxMeters: Double = 800.0): Int? {
        var best = -1; var bestD = Double.POSITIVE_INFINITY
        val cla = floor(p.y / 0.002).toInt(); val clo = floor(p.x / 0.002).toInt()
        for (r in 0..3) {
            for (dy in -r..r) for (dx in -r..r) {
                if (abs(dy) != r && abs(dx) != r) continue
                val k = ((cla + dy).toLong() shl 32) or ((clo + dx).toLong() and 0xffffffffL)
                val c = cell[k] ?: continue
                for (j in 0 until c.n) {
                    val n = c[j]
                    val d = Geo.dist(p, pt(n))
                    if (d < bestD && hasEdge(n, mode)) { best = n; bestD = d }
                }
            }
            if (best >= 0 && r >= 1) break
        }
        return if (best >= 0 && bestD <= maxMeters) best else null
    }

    fun hasEdge(n: Int, mode: RouteMode): Boolean {
        for (j in adjStart[n] until adjStart[n + 1]) if (flag(adj[j]) and mode.bit != 0) return true
        return false
    }

    /** Edge shape from `from` node to the other end. */
    fun shape(e: Int, from: Int): List<Pt> {
        val pts = ArrayList<Pt>(gCount[e] + 2)
        pts.add(pt(ea[e]))
        val s = gStart[e]
        for (i in 0 until gCount[e]) pts.add(Pt(gLon[s + i] / 1e6, gLat[s + i] / 1e6))
        pts.add(pt(eb[e]))
        return if (from == ea[e]) pts else pts.reversed()
    }
}

enum class RouteMode(val label: String, val bit: Int) {
    drive("Drive", 1), walk("Walk", 2);
    /** m/s by OSM class (0 motorway … 10 link) for driving; walking is 1.35 m/s. */
    fun speed(c: Int): Double {
        if (this == walk) return if (c == 8) 1.3 else 1.35
        return when (c) { 0 -> 29.0; 1 -> 22.0; 2 -> 15.6; 3 -> 13.4; 4, 5 -> 11.2; 10 -> 15.6; 9 -> 6.7; else -> 6.0 }
    }
    val maxSpeed: Double get() = if (this == walk) 1.35 else 29.0
    companion object { fun of(s: String?) = entries.firstOrNull { it.name == s?.lowercase() } ?: drive }
}

// MARK: - Flood rules for one routing request (snapshot of the store)

data class WaterLevel(val p: Pt, val navd: Double, val tidal: Boolean)

class FloodRules {
    var sfha = 6.0; var floodway = 20.0; var blockedFactor = 1000.0
    var warningCounty = false             // active flood warning: SFHA edges blocked
    var hotGauges = ArrayList<Pt>()       // gauges at/forecast >= minor: SFHA edges within radius blocked
    var gaugeRadius = 2000.0
    var waterLevels = ArrayList<WaterLevel>() // the below-water test
    /** Inundation libraries: per county edge range, per source the edge's flood level and the current level index. */
    var inund = ArrayList<InundRule>()

    class InundRule(val base: Int, val count: Int, val levels: ByteArray, val index: Int, val low: ByteArray?)

    enum class Verdict { ok, zone, blocked }
    data class V(val mult: Double, val v: Verdict, val why: String)

    companion object { const val underwater = "forecast underwater (inundation map)" }

    fun verdict(g: RoadGraph, e: Int): V {
        if (g.flag(e) and 16 != 0) return V(1.0, Verdict.ok, "bridge")   // elevated over the floodplain
        val z = g.zone(e)
        val inSFHA = z and 1 != 0
        // Inundation library first: blocked only where the map shows water at the current/forecast level; a covered
        // edge that stays dry gets the ordinary flood-zone penalty, not a block.
        var covered = false
        for (r in inund) {
            if (e < r.base || e >= r.base + r.count) continue
            val b = r.levels[e - r.base].toInt() and 0xff
            if (b == 254) continue
            covered = true
            if (b < 254 && b <= r.index) return V(blockedFactor, Verdict.blocked, underwater)
            val low = r.low
            if (low != null) { val l = low[e - r.base].toInt() and 0xff; if (l < 254 && l <= r.index) return V(sfha * 2, Verdict.zone, "low-lying, not connected to the water") }
        }
        if (covered) {
            if (z and 2 != 0) return V(floodway, Verdict.zone, "floodway")
            if (inSFHA) return V(sfha, Verdict.zone, "FEMA flood zone")
            return V(1.0, Verdict.ok, "")
        }
        val p = g.pt(g.ea[e])
        if (inSFHA && warningCounty) return V(blockedFactor, Verdict.blocked, "flood zone under an active warning")
        if (inSFHA && hotGauges.any { Geo.dist(p, it) <= gaugeRadius }) return V(blockedFactor, Verdict.blocked, "flood zone next to a gauge at flood stage")
        val gr = g.ground[e]
        if (gr != Short.MIN_VALUE) {
            val ft = gr / 10.0
            for (w in waterLevels) {
                if (Geo.dist(p, w.p) <= (if (w.tidal) 25_000.0 else 3_000.0) && ft < w.navd && (!w.tidal || ft < 20)) {
                    return V(blockedFactor, Verdict.blocked, "road below the current/forecast water level")
                }
            }
        }
        if (z and 2 != 0) return V(floodway, Verdict.zone, "floodway")
        if (inSFHA) return V(sfha, Verdict.zone, "FEMA flood zone")
        return V(1.0, Verdict.ok, "")
    }
}

// MARK: - Route result

data class RouteStep(val text: String, val meters: Double, val at: Pt)

data class RouteResult(
    val from: Pt, val to: Pt, val fromName: String, val toName: String, val mode: RouteMode,
    val meters: Double, val seconds: Double, val points: List<Pt>,
    val riskySegments: List<List<Pt>>, val blockedSegments: List<List<Pt>>,
    val blockedUsed: Int, val zoneUsed: Int, val avoided: Int,
    val steps: List<RouteStep>, val ms: Int, val note: String,
    val why: String = "",
    /** Google Maps waypoints at the decision points where the safe route leaves the plain shortest path. */
    val handoffWaypoints: List<Pt> = emptyList(), val divergences: Int = 0,
    /** Street segments on the plain shortest path that the inundation map puts under water, avoided here. */
    val underwaterAvoided: Int = 0, val underwaterUsed: Int = 0, val inundNote: String = "",
) {
    /** Same builder as the assistant's route sentence, so the card always matches the counts. */
    val summary: String get() = Say.route(toName, meters, seconds, mode.name, blockedUsed, zoneUsed, avoided, why, underwaterAvoided, underwaterUsed, inundNote)

    /** Google Maps directions URL (no key): the safe route's decision points as waypoints, so Google is steered
     *  onto the flood-avoiding streets. Google may still route differently between them. */
    val googleURL: Uri get() {
        val b = Uri.parse("https://www.google.com/maps/dir/").buildUpon()
            .appendQueryParameter("api", "1")
            .appendQueryParameter("origin", "${fmt(from.y, 6)},${fmt(from.x, 6)}")
            .appendQueryParameter("destination", "${fmt(to.y, 6)},${fmt(to.x, 6)}")
            .appendQueryParameter("travelmode", if (mode == RouteMode.drive) "driving" else "walking")
        if (handoffWaypoints.isNotEmpty()) b.appendQueryParameter("waypoints", handoffWaypoints.joinToString("|") { "${fmt(it.y, 6)},${fmt(it.x, 6)}" })
        val u = b.build()
        flog.notice("[Flood] google handoff waypoints=${handoffWaypoints.size} divergences=$divergences url_len=${u.toString().length}")
        return u
    }
}

// MARK: - A*

object AStar {
    private class Heap {
        var k = DoubleArray(1024); var v = IntArray(1024); var n = 0
        fun push(key: Double, x: Int) {
            if (n == k.size) { k = k.copyOf(n * 2); v = v.copyOf(n * 2) }
            var i = n++; k[i] = key; v[i] = x
            while (i > 0) { val p = (i - 1) / 2; if (k[p] <= k[i]) break; swap(p, i); i = p }
        }
        fun pop(): Int {
            val top = v[0]; n--
            if (n > 0) {
                k[0] = k[n]; v[0] = v[n]; var i = 0
                while (true) {
                    val l = 2 * i + 1; val r = l + 1; var m = i
                    if (l < n && k[l] < k[m]) m = l
                    if (r < n && k[r] < k[m]) m = r
                    if (m == i) break
                    swap(i, m); i = m
                }
            }
            return top
        }
        private fun swap(a: Int, b: Int) { val tk = k[a]; k[a] = k[b]; k[b] = tk; val tv = v[a]; v[a] = v[b]; v[b] = tv }
    }

    /** Returns edges as (edgeIndex, fromNode), or null. */
    fun run(g: RoadGraph, s: Int, t: Int, mode: RouteMode, rules: FloodRules?): List<Pair<Int, Int>>? {
        val n = g.nodeCount
        val dist = DoubleArray(n) { Double.POSITIVE_INFINITY }
        val prevEdge = IntArray(n) { -1 }
        val done = BooleanArray(n)
        val target = g.pt(t)
        val heap = Heap()
        dist[s] = 0.0
        heap.push(0.0, s)
        val cache = HashMap<Int, Double>()
        while (heap.n > 0) {
            val u = heap.pop()
            if (done[u]) continue
            done[u] = true
            if (u == t) break
            for (j in g.adjStart[u] until g.adjStart[u + 1]) {
                val e = g.adj[j]
                if (g.flag(e) and mode.bit == 0) continue
                val forward = g.ea[e] == u
                if (mode == RouteMode.drive) {
                    if (forward && g.flag(e) and 8 != 0) continue
                    if (!forward && g.flag(e) and 4 != 0) continue
                }
                val v = if (forward) g.eb[e] else g.ea[e]
                if (done[v]) continue
                var mult = 1.0
                if (rules != null) mult = cache.getOrPut(e) { rules.verdict(g, e).mult }
                val nd = dist[u] + g.len[e] / mode.speed(g.cls(e)) * mult
                if (nd < dist[v]) {
                    dist[v] = nd; prevEdge[v] = e
                    heap.push(nd + Geo.dist(g.pt(v), target) / mode.maxSpeed, v)
                }
            }
        }
        if (dist[t] == Double.POSITIVE_INFINITY) return null
        val path = ArrayList<Pair<Int, Int>>()
        var cur = t
        while (cur != s) {
            val e = prevEdge[cur]
            val from = if (g.ea[e] == cur) g.eb[e] else g.ea[e]
            path.add(e to from); cur = from
        }
        return path.reversed()
    }
}

// MARK: - Router: graph management, search, shelters, logs

data class SearchItem(val name: String, val kind: String, val p: Pt) {
    val lower: String get() = name.lowercase()
    val id: String get() = "$kind|$name|${p.x},${p.y}"

    companion object {
        fun load(rids: List<String>): List<SearchItem> {
            val out = ArrayList<SearchItem>()
            for (rid in rids) {
                val o = Pack.text("search_$rid.json")?.let { try { JSON.parseToJsonElement(it).jsonObject } catch (e: Exception) { null } } ?: continue
                o.arr("streets")?.forEach { r -> val s = r as? JsonArray ?: return@forEach
                    if (s.size == 3) { val n = s.str(0); val la = s.num(1); val lo = s.num(2); if (n != null && la != null && lo != null) out.add(SearchItem(n, "street", Pt(lo, la))) } }
                o.arr("pois")?.forEach { r -> val s = r as? JsonArray ?: return@forEach
                    if (s.size == 4) { val n = s.str(0); val k = s.str(1); val la = s.num(2); val lo = s.num(3); if (n != null && k != null && la != null && lo != null) out.add(SearchItem(n, k, Pt(lo, la))) } }
                o.arr("addresses")?.forEach { r -> val s = r as? JsonArray ?: return@forEach
                    if (s.size == 4) { val h = s.str(0); val st = s.str(1); val la = s.num(2); val lo = s.num(3); if (h != null && st != null && la != null && lo != null) out.add(SearchItem("$h $st", "address", Pt(lo, la))) } }
            }
            flog.notice("[Flood] search index ${out.size} entries from [${rids.joinToString(",")}]")
            return out
        }
    }
}

object Router {
    var current by mutableStateOf<RouteResult?>(null)
    var busy by mutableStateOf(false)
    var lastError by mutableStateOf<String?>(null)
    @Volatile private var graph: RoadGraph? = null
    private var graphKey = ""
    @Volatile private var search: List<SearchItem> = emptyList()
    private val lock = Mutex()

    /** County road graphs available on the phone (downloaded packs, then the ones shipped in the app). */
    val availableRids: List<String> get() = Counties.list.map { "c${it.fips}" }.filter { Pack.exists("roads_$it.bin") }

    fun clear() { current = null }

    suspend fun ensureGraph(): RoadGraph? = lock.withLock {
        val rids = availableRids
        val key = rids.joinToString(",")
        graph?.let { if (key == graphKey) return@withLock it }
        if (rids.isEmpty()) return@withLock null
        val g = withContext(Dispatchers.Default) { RoadGraph.load(rids) }
        graph = g; graphKey = key
        search = withContext(Dispatchers.Default) { SearchItem.load(rids) }
        g
    }

    fun rules(p: Pt): FloodRules {
        val r = FloodRules()
        val rc = RemoteSettings.routing
        r.sfha = rc["sfha"] ?: 6.0; r.floodway = rc["floodway"] ?: 20.0; r.gaugeRadius = rc["gauge_radius_m"] ?: 2000.0
        if ((rc["warning_sfha_blocked"] ?: 1.0) > 0) { val c = Counties.at(p); if (c != null && Store.warningCounties.contains(c.fips)) r.warningCounty = true }
        for (g in Store.gauges?.value?.gauges?.values ?: emptyList()) {
            val pt = Pt(g.lon, g.lat)
            val w = g.worst
            if (w.rank >= FloodCategory.minor.rank && w != FloodCategory.unknown) r.hotGauges.add(pt)
            val level = listOfNotNull(g.latest?.v, g.crest()?.v).maxOrNull()
            if (level != null) g.navd88(level)?.let { r.waterLevels.add(WaterLevel(pt, it, g.tidal)) }
        }
        inundNote = addInundation(r, graph, p, Store.gauges?.value?.gauges)
        return r
    }

    private val inundLibs = HashMap<String, InundCounty>()
    /** "NOAA coastal inundation map, The Battery forecast 6.9 ft" for the spot's county (empty if none). */
    var inundNote by mutableStateOf("")
        private set

    private fun lib(rid: String): InundCounty = synchronized(inundLibs) { inundLibs.getOrPut(rid) { Inundation.load(rid) ?: InundCounty(rid, emptyList()) } }

    /** Adds the inundation rules for every county in the graph; returns the note for the spot's county. */
    fun addInundation(r: FloodRules, graph: RoadGraph?, p: Pt, gauges: Map<String, Gauge>?, now: java.time.Instant = java.time.Instant.now()): String {
        val g = graph ?: return ""
        val notes = ArrayList<String>()
        for (rid in g.counties) {
            val lib = lib(rid)
            val base = g.edgeBase[rid] ?: continue; val n = g.edgeCountOf[rid] ?: continue
            if (lib.sources.isEmpty()) continue
            for (st in Inundation.states(lib, gauges, now)) {
                if (st.source.edgeLevel.size != n) continue
                r.inund.add(FloodRules.InundRule(base, n, st.source.edgeLevel, st.index, st.source.lowLevel?.takeIf { it.size == n }))
                val blocked = if (st.index < 0) 0 else st.source.edgeLevel.count { val b = it.toInt() and 0xff; b < 254 && b <= st.index }
                flog.notice("[Flood] inundation source=${st.source.id} gauge=${st.source.gauge} water=${st.water?.let { fmt(it, 2) } ?: "-"} level=${st.levelText} levels=${st.source.levels.size} blocked_edges=$blocked county=$rid")
                if (Counties.at(p)?.let { "c${it.fips}" } == rid) notes.add("${st.label}, ${st.gaugeText}")
            }
        }
        if (r.inund.isEmpty()) flog.notice("[Flood] inundation: no library for these counties; using the FEMA-zone rule")
        return notes.firstOrNull() ?: ""
    }

    /** Current inundation level per library for the map layer. */
    fun inundStates(): List<Pair<String, InundState>> {
        val gs = Store.gauges?.value?.gauges
        return Counties.list.map { "c${it.fips}" }.flatMap { rid -> Inundation.states(lib(rid), gs).map { rid to it } }
    }

    /** Route from A to B avoiding flooding. Logs one [Flood] route line. */
    suspend fun route(from: Pt, fromName: String, to: Pt, toName: String, mode: RouteMode, setCurrent: Boolean = true): RouteResult? {
        withContext(Dispatchers.Main) { busy = true; lastError = null }
        try {
            val t0 = System.currentTimeMillis()
            val g = ensureGraph()
            if (g == null) {
                withContext(Dispatchers.Main) { lastError = "No road map on this phone for this area yet." }
                flog.error("[Flood] route failed: no road graph on phone")
                return null
            }
            val rules = withContext(Dispatchers.Main) { rules(from) }
            val note = inundNote
            val r = withContext(Dispatchers.Default) { plan(g, from, fromName, to, toName, mode, rules, t0) }?.copy(inundNote = note)
            if (r == null) {
                withContext(Dispatchers.Main) { lastError = "No ${if (mode == RouteMode.drive) "driving" else "walking"} route found between these points on the saved road map." }
                flog.error("[Flood] route to $toName mode=${mode.name} failed: no path")
                return null
            }
            if (setCurrent) withContext(Dispatchers.Main) { current = r }
            flog.notice("[Flood] route${if (setCurrent) "" else " candidate"} to $toName mode=${mode.name} mi=${fmt(r.meters / 1609.344, 2)} km=${fmt(r.meters / 1000, 2)} min=${fmt(r.seconds / 60, 1)} blocked_edges=${r.blockedUsed} zone_edges=${r.zoneUsed} avoided_zone_edges=${r.avoided} underwater_avoided=${r.underwaterAvoided} underwater_used=${r.underwaterUsed} inund=${r.inundNote.ifEmpty { "none" }} steps=${r.steps.size} ms=${r.ms}")
            return r
        } finally {
            withContext(Dispatchers.Main) { busy = false }
        }
    }

    fun plan(g: RoadGraph, from: Pt, fromName: String, to: Pt, toName: String, mode: RouteMode, rules: FloodRules, t0: Long): RouteResult? {
        val s = g.nearest(from, mode) ?: return null
        val t = g.nearest(to, mode) ?: return null
        val safe = AStar.run(g, s, t, mode, rules) ?: return null
        val plain = AStar.run(g, s, t, mode, null) ?: emptyList()
        val pts = arrayListOf(from)
        val risky = ArrayList<List<Pt>>(); val blockedSeg = ArrayList<List<Pt>>()
        var meters = 0.0; var secs = 0.0; var blocked = 0; var zoneN = 0
        for ((e, fromNode) in safe) {
            val shp = g.shape(e, fromNode)
            pts.addAll(shp)
            meters += g.len[e]; secs += g.len[e] / mode.speed(g.cls(e))
            when (rules.verdict(g, e).v) {
                FloodRules.Verdict.blocked -> { blocked++; risky.add(shp); blockedSeg.add(shp) }
                FloodRules.Verdict.zone -> { zoneN++; risky.add(shp) }
                FloodRules.Verdict.ok -> {}
            }
        }
        pts.add(to)
        val safeSet = safe.map { it.first }.toHashSet()
        val avoided = plain.count { !safeSet.contains(it.first) && rules.verdict(g, it.first).v != FloodRules.Verdict.ok }
        val steps = steps(g, safe, toName)
        val (wps, div) = decisionPoints(g, safe, plain)
        val uwAvoided = plain.count { !safeSet.contains(it.first) && rules.verdict(g, it.first).why == FloodRules.underwater }
        val uwUsed = safe.count { rules.verdict(g, it.first).why == FloodRules.underwater }
        val note = when {
            blocked > 0 -> "$blocked road segment${if (blocked == 1) "" else "s"} on this route may be flooded and could not be avoided (often right at the start or end). Check before you go."
            zoneN > 0 -> "Passes through $zoneN segment${if (zoneN == 1) "" else "s"} in a FEMA flood zone (no active flooding reported there)."
            else -> ""
        }
        return RouteResult(from, to, fromName, toName, mode, meters, secs, pts, risky, blockedSeg, blocked, zoneN, avoided, steps,
            When.ms(t0), note, handoffWaypoints = wps, divergences = div, underwaterAvoided = uwAvoided, underwaterUsed = uwUsed)
    }

    /** Where the safe route leaves the plain shortest path: one waypoint just after each divergence and one in the
     *  middle of each detour (next to the avoided flood-zone edges), longest detours first, max 9, then in route
     *  order. With no divergence, 2 points along the route keep Google on the same streets. */
    fun decisionPoints(g: RoadGraph, safe: List<Pair<Int, Int>>, plain: List<Pair<Int, Int>>): Pair<List<Pt>, Int> {
        fun nodes(p: List<Pair<Int, Int>>): List<Int> {
            val last = p.lastOrNull() ?: return emptyList()
            return p.map { it.second } + (if (g.ea[last.first] == last.second) g.eb[last.first] else g.ea[last.first])
        }
        val sn = nodes(safe); val pn = nodes(plain).toHashSet()
        val detours = ArrayList<Pair<Int, Int>>()
        var i = 0
        while (i < sn.size) {
            if (!pn.contains(sn[i])) {
                var j = i
                while (j + 1 < sn.size && !pn.contains(sn[j + 1])) j++
                detours.add(i to j); i = j + 1
            } else i++
        }
        var picks = ArrayList<Pair<Int, Int>>()
        // Swift's sort is not stable either way; ties keep the route order here.
        for (d in detours.sortedByDescending { it.second - it.first }) {
            picks.add(d.first to (d.second - d.first))
            if (d.second - d.first >= 2) picks.add((d.first + d.second) / 2 to (d.second - d.first))
            if (picks.size >= 9) break
        }
        if (detours.isEmpty() && sn.size > 4) picks = arrayListOf(sn.size / 3 to 0, 2 * sn.size / 3 to 0)
        val idx = picks.take(9).map { it.first }.toSortedSet().toList()
        return idx.map { g.pt(sn[it]) } to detours.size
    }

    fun steps(g: RoadGraph, path: List<Pair<Int, Int>>, toName: String): List<RouteStep> {
        val out = ArrayList<RouteStep>()
        var curName = ""; var acc = 0.0; var startPt: Pt? = null
        var lastBearing: Double? = null
        fun bearing(a: Pt, b: Pt) = atan2((b.x - a.x) * cos(a.y * Math.PI / 180), b.y - a.y) * 180 / Math.PI
        fun label(n: String) = n.ifEmpty { "the unnamed road" }
        for ((i, pe) in path.withIndex()) {
            val (e, from) = pe
            val shp = g.shape(e, from)
            val ni = g.name[e]
            val n = if (ni >= 0 && ni < g.names.size) g.names[ni] else ""
            val b0 = bearing(shp[0], shp[1]); val b1 = bearing(shp[shp.size - 2], shp[shp.size - 1])
            if (i == 0) {
                curName = n; startPt = shp[0]
                out.add(RouteStep("Start on ${label(n)}", 0.0, shp[0]))
            } else if (n != curName) {
                var d = b0 - (lastBearing ?: b0)
                while (d > 180) d -= 360; while (d < -180) d += 360
                val turn = when {
                    abs(d) < 25 -> "Continue onto"
                    abs(d) < 60 -> if (d > 0) "Bear right onto" else "Bear left onto"
                    abs(d) < 150 -> if (d > 0) "Turn right onto" else "Turn left onto"
                    else -> "Make a U-turn onto"
                }
                if (out.isNotEmpty()) out[out.size - 1] = out.last().copy(meters = acc)
                out.add(RouteStep("$turn ${label(n)}", 0.0, shp[0]))
                curName = n; acc = 0.0
            }
            acc += g.len[e]; lastBearing = b1
        }
        if (out.isNotEmpty()) out[out.size - 1] = out.last().copy(meters = acc)
        val end = path.lastOrNull()?.let { g.pt(if (it.second == g.ea[it.first]) g.eb[it.first] else g.ea[it.first]) } ?: (startPt ?: Pt(0.0, 0.0))
        out.add(RouteStep("Arrive at $toName", 0.0, end))
        return out
    }

    suspend fun graphForMap(): RoadGraph? = ensureGraph()

    // MARK: shelters ranked by safe travel time

    /** Open > unknown/designated > full, then by safe-route time over the nearest few by distance. */
    suspend fun routeToNearestShelter(p: Pt, fromName: String, mode: RouteMode): RouteResult? {
        val ranked = rankShelters(p, mode, 4)
        val top = ranked.firstOrNull() ?: return null
        val warned = Counties.at(p)?.let { Store.warningCounties.contains(it.fips) } ?: false
        val skipped = lastSkippedInZone
        val best = top.route.copy(why = (if (warned) "Nearest shelter by safe route under the active flood warning (flood-zone roads count as blocked)." else "Nearest shelter by safe route.") +
            (if (skipped > 0) " Skipped $skipped closer site${if (skipped == 1) "" else "s"} in a FEMA flood zone." else "") +
            (if (top.shelter.inFloodZone) " Warning: this site is in flood zone ${top.shelter.fld_zone ?: "A"}${if (warned) "; no reachable site outside the flood zone was found" else ""}." else ""))
        withContext(Dispatchers.Main) { current = best }
        flog.notice("[Flood] nearest shelter by safe route: ${best.toName} ${fmt(best.seconds / 60, 1)} min zone=${top.shelter.fld_zone ?: "not checked"}")
        return best
    }

    data class RankedShelter(val shelter: Shelter, val route: RouteResult)
    @Volatile var lastSkippedInZone = 0
        private set

    /** Shelters ranked for the picker and the nearest-shelter answer: open > designated > full, then safe-route time.
     *  Sites in a FEMA high-risk zone are never picked under an active warning unless nothing else is reachable, and
     *  otherwise count triple time. (Same rule as the iPhone.) */
    suspend fun rankShelters(p: Pt, mode: RouteMode, limit: Int = 8): List<RankedShelter> {
        val all = Store.shelters?.value?.shelters ?: emptyList()
        fun status(s: Shelter) = if (s.open) 0 else if ((s.status ?: "").uppercase().contains("FULL")) 2 else 1
        val cands = all.sortedBy { Geo.dist(p, it.pt) }.take(limit + 4)
        val warned = Counties.at(p)?.let { Store.warningCounties.contains(it.fips) } ?: false
        val out = ArrayList<RankedShelter>()
        for (s in cands) {
            val label = s.title + if (s.open) " (open)" else " (designated shelter, not reported open)"
            val r = route(p, Store.spotLabel, s.pt, label, mode, setCurrent = false) ?: continue
            out.add(RankedShelter(s, r))
        }
        val nearestDry = out.filter { !it.shelter.inFloodZone }.minOfOrNull { it.route.seconds }
        lastSkippedInZone = out.count { it.shelter.inFloodZone && it.route.seconds < (nearestDry ?: 0.0) }
        val sorted = out.sortedWith(compareBy<RankedShelter>(
            { if (it.shelter.inFloodZone && warned && nearestDry != null) 1 else 0 },
            { status(it.shelter) },
            { it.route.seconds * (if (it.shelter.inFloodZone) 3 else 1) }))
        flog.notice("[Flood] shelters ranked n=${sorted.size} warning=$warned in_zone=${sorted.count { it.shelter.inFloodZone }} skipped_closer_in_zone=$lastSkippedInZone first=${sorted.firstOrNull()?.shelter?.title ?: "-"}")
        return sorted.take(limit)
    }

    /** Text answer for the assistant's route tool. */
    suspend fun toolRoute(from: String, to: String, mode: String): String {
        val m = RouteMode.of(mode)
        val start = resolve(from.ifEmpty { "here" }) ?: return "I could not find the start '$from' on the saved maps."
        val res = if (to.lowercase().contains("shelter")) routeToNearestShelter(start.p, start.name, m)
        else {
            val dest = resolve(to) ?: return "I could not find '$to' on the saved maps."
            route(start.p, start.name, dest.p, dest.name, m)
        }
        if (res == null) return lastError ?: "No route found."
        val steps = res.steps.take(3).joinToString("; ") { s -> if (s.meters > 0) "${s.text} for ${Say.mi(s.meters)}" else s.text }
        return "Route to " + res.summary + " First steps: $steps. The route is on the Map tab."
    }

    // MARK: offline search

    suspend fun find(q: String, limit: Int = 25): List<SearchItem> {
        ensureGraph()
        val s = q.trim().lowercase()
        if (s.isEmpty()) return emptyList()
        val out = ArrayList<SearchItem>()
        val parts = s.split(",").mapNotNull { it.trim().toDoubleOrNull() }
        if (parts.size == 2 && abs(parts[0]) <= 90) out.add(SearchItem("${fmt(parts[0], 5)}, ${fmt(parts[1], 5)}", "coordinates", Pt(parts[1], parts[0])))
        for (p in CloudStore.places) if (p.name.lowercase().contains(s)) out.add(SearchItem(p.name, "saved place", p.point))
        for (p in Store.presets) if (p.name.lowercase().contains(s) || p.id.contains(s)) out.add(SearchItem(p.name, "demo place", Pt(p.lon, p.lat)))
        if (s.contains("shelter")) for ((sh, _) in Store.nearestShelters(5)) out.add(SearchItem(sh.title, if (sh.open) "open shelter" else "designated shelter", sh.pt))
        val tokens = s.split(" ").filter { it.isNotEmpty() }
        val hits = ArrayList<SearchItem>()
        for (item in search) { val l = item.lower; if (tokens.all { l.contains(it) }) { hits.add(item); if (hits.size >= limit * 4) break } }
        val ranked = hits.sortedWith(compareBy<SearchItem>({ if (it.lower.startsWith(s)) 0 else 1 }, { it.lower.length }))
        out.addAll(ranked.take(limit))
        return out.take(limit)
    }

    /** "Manville", "40.5,-74.6", "nearest shelter", a saved place, a POI or an address. */
    suspend fun resolve(text: String): SearchItem? {
        val t = text.lowercase()
        if (t == "here" || t == "me" || t.contains("my location") || t.contains("current")) Store.point?.let { return SearchItem(Store.spotLabel, "spot", it) }
        Store.presets.firstOrNull { it.id == t }?.let { return SearchItem(it.name, "demo place", Pt(it.lon, it.lat)) }
        return find(text, 1).firstOrNull()
    }

    fun min2(a: Int, b: Int) = min(a, b)
    fun max2(a: Int, b: Int) = max(a, b)
}
