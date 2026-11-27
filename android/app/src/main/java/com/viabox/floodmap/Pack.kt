package com.viabox.floodmap

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

// MARK: - Offline data pack: the iPhone bundle's Resources/pack (APK assets "pack/") plus downloaded county packs.

object Pack {
    lateinit var ctx: Context
    /** Downloaded county pack folders (searched before the bundled assets). */
    @Volatile var extraDirs: List<File> = emptyList()
    private val assetNames: Set<String> by lazy { (ctx.assets.list("pack") ?: emptyArray()).toSet() }

    /** For unit tests: read from a folder instead of the APK assets. */
    var testDir: File? = null

    fun exists(name: String): Boolean =
        extraDirs.any { File(it, name).exists() } || testDir?.let { File(it, name).exists() } ?: assetNames.contains(name)

    fun bytes(name: String): ByteArray? {
        for (d in extraDirs) { val f = File(d, name); if (f.exists()) return f.readBytes() }
        testDir?.let { val f = File(it, name); return if (f.exists()) f.readBytes() else null }
        if (!assetNames.contains(name)) return null
        return try { ctx.assets.open("pack/$name").use { it.readBytes() } } catch (e: Exception) { null }
    }

    fun text(name: String): String? = bytes(name)?.toString(Charsets.UTF_8)

    inline fun <reified T> decode(name: String): T? {
        val t = text(name) ?: run { flog.error("[Flood] pack file missing: $name"); return null }
        return try { JSON.decodeFromString<T>(t) } catch (e: Exception) { flog.error("[Flood] pack decode $name failed: $e"); null }
    }

    fun manifest(): Manifest? = decode("manifest.json")

    @Serializable private data class RawZone(val z: String? = null, val s: String? = null, val k: String = "", val b: Double? = null, val d: Double? = null, val v: String? = null, val r: List<List<List<Double>>> = emptyList())
    @Serializable private data class RawZones(val fetched: String? = null, val source: String? = null, val zones: List<RawZone> = emptyList())
    @Serializable private data class RawLine(val e: Double, val v: String? = null, val c: List<List<Double>> = emptyList())
    @Serializable private data class RawLines(val lines: List<RawLine> = emptyList())
    @Serializable private data class ElevHeader(val w: Int, val h: Int, val bbox: List<Double>, val scale: Double, val res_m: Int, val fetched: String? = null, val source: String = "")
    @Serializable private data class ElevChecks(val regions: Map<String, ElevCheck> = emptyMap())

    private fun pts(a: List<List<Double>>): List<Pt> = a.mapNotNull { if (it.size >= 2) Pt(it[0], it[1]) else null }

    /** Heavy (Philadelphia is ~3,500 polygons): call off the main thread. */
    fun loadRegion(r: Region): RegionData {
        val t0 = System.currentTimeMillis()
        val rz = decode<RawZones>("zones_${r.id}.json")
        val zones = (rz?.zones ?: emptyList()).mapNotNull { z ->
            val rings = z.r.map(::pts)
            val outer = rings.firstOrNull() ?: return@mapNotNull null
            if (outer.size < 3) return@mapNotNull null
            Zone(z.z ?: "?", z.s ?: "", Risk.of(z.k), z.b, z.d, z.v ?: "", rings,
                outer.minOf { it.x }, outer.minOf { it.y }, outer.maxOf { it.x }, outer.maxOf { it.y })
        }
        val lines = (decode<RawLines>("bfe_${r.id}.json")?.lines ?: emptyList()).map { BFELine(it.e, it.v ?: "", pts(it.c)) }
        var elev: ElevGrid? = null
        val h = decode<ElevHeader>("elev_${r.id}.json")
        val d = bytes("elev_${r.id}.bin")
        if (h != null && d != null && d.size == h.w * h.h * 2) {
            val arr = ShortArray(h.w * h.h)
            ByteBuffer.wrap(d).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(arr)
            elev = ElevGrid(h.w, h.h, h.bbox, h.scale, h.res_m, When.parse(h.fetched), h.source, arr)
        }
        val check = decode<ElevChecks>("elev_check.json")?.regions?.get(r.id)
        flog.notice("[Flood] pack region ${r.id} loaded: ${zones.size} zones, ${lines.size} BFE lines, elev ${elev?.let { "${it.w}x${it.h}@${it.resM}m" } ?: "none"} in ${When.ms(t0)} ms")
        return RegionData(r, zones, lines, elev, Outline(), When.parse(rz?.fetched), rz?.source ?: "FEMA NFHL", check)
    }

    /** Zone polygons as GeoJSON for the map (risk class + zone in properties). */
    fun zonesGeoJson(rd: RegionData): String {
        val sb = StringBuilder("{\"type\":\"FeatureCollection\",\"features\":[")
        var first = true
        for (z in rd.zones.sortedBy { it.risk.order }) {
            if (z.risk == Risk.minimal || z.risk == Risk.water) continue
            if (!first) sb.append(','); first = false
            sb.append("{\"type\":\"Feature\",\"properties\":{\"k\":\"").append(z.risk.name).append("\",\"z\":\"").append(z.zone.replace("\"", "")).append("\"},")
            sb.append("\"geometry\":{\"type\":\"Polygon\",\"coordinates\":[")
            z.rings.forEachIndexed { i, ring ->
                if (i > 0) sb.append(',')
                sb.append('[')
                ring.forEachIndexed { j, p -> if (j > 0) sb.append(','); sb.append('[').append(p.x).append(',').append(p.y).append(']') }
                sb.append(']')
            }
            sb.append("]}}")
        }
        return sb.append("]}").toString()
    }
}

// MARK: - Counties (pack list; Remote Config "pack_list" can replace it)

@Serializable
data class CountyInfo(val fips: String, val name: String, val bbox: List<Double>) {
    fun contains(p: Pt) = p.x >= bbox[0] && p.x <= bbox[2] && p.y >= bbox[1] && p.y <= bbox[3]
    /** NWS county UGC code, e.g. NJC017. */
    val ugc: String get() = (if (fips.startsWith("34")) "NJC" else if (fips.startsWith("42")) "PAC" else "??C") + fips.takeLast(3)
}

object Counties {
    @Volatile var list: List<CountyInfo> = listOf(
        CountyInfo("34017", "Hudson County, NJ", listOf(-74.166, 40.643, -73.984, 40.823)),
        CountyInfo("42101", "Philadelphia County, PA", listOf(-75.2803, 39.867, -74.9558, 40.1379)),
        CountyInfo("34009", "Cape May County, NJ", listOf(-75.06, 38.85, -74.54, 39.33)),
        CountyInfo("34035", "Somerset County, NJ", listOf(-74.80, 40.40, -74.46, 40.78)),
    )
    fun at(p: Pt) = list.firstOrNull { it.contains(p) }
    fun named(fips: String) = list.firstOrNull { it.fips == fips }
    /** Bundled demo region -> county. */
    val regionFips = mapOf("philadelphia" to "42101", "hoboken" to "34017", "oceancity" to "34009", "manville" to "34035")
}

// MARK: - County packs (Firebase Hosting, free plan: https://floodmap-ig67b1.web.app/packs/manifest.json)

@Serializable data class PackFile(val bytes: Long = 0, val sha256: String = "")

@Serializable
data class PackManifest(val fips: String, val rid: String, val name: String, val bbox: List<Double>, val version: Int, val built_at: String = "",
                        val files: Map<String, PackFile> = emptyMap(), val total_bytes: Long = 0, val base: String? = null)

@Serializable data class HostedIndex(val updated: String = "", val packs: Map<String, PackManifest> = emptyMap())

object PackManager {
    const val host = "https://floodmap-ig67b1.web.app/"
    val installed = androidx.compose.runtime.mutableStateMapOf<String, PackManifest>()
    val downloading = androidx.compose.runtime.mutableStateListOf<String>()
    var lastNote by androidx.compose.runtime.mutableStateOf("")
    private val lastCheck = mutableMapOf<String, Long>()
    private var index: Pair<HostedIndex, Long>? = null

    val root: File get() = File(Pack.ctx.filesDir, "packs").apply { mkdirs() }

    fun init() {
        for (dir in root.listFiles() ?: emptyArray()) {
            val v = (dir.listFiles() ?: emptyArray()).mapNotNull { if (it.name.startsWith("v")) it.name.drop(1).toIntOrNull() else null }.maxOrNull() ?: continue
            val f = File(dir, "v$v/manifest.json")
            val m = try { JSON.decodeFromString<PackManifest>(f.readText()) } catch (e: Exception) { continue }
            installed[m.fips] = m
        }
        updateDirs()
        if (installed.isNotEmpty()) flog.notice("[Flood] packs on phone: ${installed.values.joinToString { "${it.fips} v${it.version} ${it.total_bytes / 1024} KB" }}")
    }

    private fun updateDirs() { Pack.extraDirs = installed.values.map { File(root, "${it.fips}/v${it.version}") } }

    val regions: List<Region> get() = installed.values.sortedBy { it.fips }.map { Region(it.rid, it.name, it.bbox, it.name.takeLast(2)) }

    /** Counties to keep fresh: home (GPS), saved places, and any county under an active flood warning. */
    fun wanted(): Map<String, String> {
        val w = mutableMapOf<String, String>()
        Store.gpsPoint?.let { g -> Counties.at(g)?.let { w[it.fips] = "home" } }
        for (p in CloudStore.places) p.fips?.let { f -> w[f] = w[f] ?: "saved place" }
        for (c in Counties.list) if (Store.warningCounties.contains(c.fips)) w[c.fips] = "flood warning"
        return w
    }

    /** Weekly check, or immediately for a warning / new saved place. Plain HTTPS: no Firebase account needed. */
    fun refresh(reason: String, force: Boolean = false) {
        if (!Store.online) return
        val days = RemoteSettings.packRefreshDays
        for ((fips, why) in wanted()) {
            val stale = System.currentTimeMillis() - (lastCheck[fips] ?: 0L) > maxOf(1.0, days) * 86_400_000
            if (force || stale || (why == "flood warning" && lastCheck[fips] == null)) {
                App.scope.launch { ensure(fips, "$reason: $why") }
            }
        }
    }

    private suspend fun hostedIndex(): HostedIndex? {
        index?.let { if (System.currentTimeMillis() - it.second < 300_000) return it.first }
        val t0 = System.currentTimeMillis()
        val d = Live.get(host + "packs/manifest.json", timeoutMs = 15_000)
        val i = d?.let { try { JSON.decodeFromString<HostedIndex>(it.toString(Charsets.UTF_8)) } catch (e: Exception) { null } }
        if (i == null) { flog.error("[Flood] pack index unavailable from hosting"); return null }
        index = i to System.currentTimeMillis()
        flog.notice("[Flood] pack index from hosting: ${i.packs.size} packs, updated ${i.updated}, ${When.ms(t0)} ms")
        return i
    }

    fun sha256(b: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }

    /** Download (or update) one county pack: hosted manifest -> files -> sha256 check -> install. */
    suspend fun ensure(fips: String, reason: String): Boolean {
        if (downloading.contains(fips)) return false
        withContext(Dispatchers.Main) { downloading.add(fips) }
        lastCheck[fips] = System.currentTimeMillis()
        val t0 = System.currentTimeMillis()
        try {
            val idx = hostedIndex()
            val m = idx?.packs?.get(fips)
            val base = m?.base
            if (m == null || base == null) {
                lastNote = "No hosted pack for $fips"
                flog.notice("[Flood] pack $fips: not in hosted index ($reason)")
                return false
            }
            installed[fips]?.let { if (it.version >= m.version) { flog.notice("[Flood] pack $fips v${m.version} already on phone"); return true } }
            val dir = File(root, "$fips/v${m.version}")
            val tmp = File(root, "$fips/.v${m.version}-tmp")
            tmp.deleteRecursively(); tmp.mkdirs()
            flog.notice("[Flood] pack $fips v${m.version} download start: ${m.files.size} files ${m.total_bytes / 1024} KB ($reason)")
            for ((name, f) in m.files.toSortedMap()) {
                val data = Live.get(host + base + name, timeoutMs = 60_000) ?: throw Exception("download failed: $name")
                val got = sha256(data)
                if (got != f.sha256) throw Exception("sha256 mismatch for $name")
                File(tmp, name).writeBytes(data)
            }
            File(tmp, "manifest.json").writeText(JSON.encodeToString(PackManifest.serializer(), m))
            dir.deleteRecursively()
            if (!tmp.renameTo(dir)) throw Exception("could not move pack into place")
            withContext(Dispatchers.Main) {
                installed[fips] = m
                updateDirs()
                lastNote = "${m.name} pack v${m.version} saved on this phone"
            }
            flog.notice("[Flood] pack $fips v${m.version} installed ${m.files.size} files ${m.total_bytes / 1024} KB in ${When.ms(t0)} ms")
            withContext(Dispatchers.Main) { Store.packInstalled(m) }
            return true
        } catch (e: Exception) {
            lastNote = "Pack $fips download failed"
            flog.error("[Flood] pack $fips failed after ${When.ms(t0)} ms: ${e.message}")
            return false
        } finally {
            withContext(Dispatchers.Main) { downloading.remove(fips) }
        }
    }
}

// Small helpers for loosely-typed JSON (search index rows mix strings and numbers).
fun JsonArray.str(i: Int): String? = getOrNull(i)?.jsonPrimitive?.contentOrNull
fun JsonArray.num(i: Int): Double? = getOrNull(i)?.jsonPrimitive?.doubleOrNull
fun JsonObject.arr(k: String): JsonArray? = get(k) as? JsonArray
