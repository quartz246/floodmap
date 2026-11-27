package com.viabox.floodmap

import android.util.Log
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import java.math.BigDecimal
import java.math.RoundingMode
import java.time.Instant
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

// MARK: - Log: every step prints one "[Flood] ..." line (logcat tag "Flood"), same lines as the iPhone app.

object flog {
    var sink: ((String) -> Unit)? = null
    fun notice(s: String) { out(Log.INFO, s) }
    fun error(s: String) { out(Log.ERROR, s) }
    private fun out(level: Int, s: String) {
        try { Log.println(level, "Flood", s) } catch (_: Throwable) { println(s) }
        sink?.invoke(s)
    }
}

/** printf-style number formatting that rounds exactly like Swift's String(format:) (C printf: the binary value, ties to even). */
fun fmt(x: Double, digits: Int): String {
    if (x.isNaN() || x.isInfinite()) return x.toString()
    val s = BigDecimal(x).setScale(digits, RoundingMode.HALF_EVEN).toPlainString()
    // C prints "-0.0" for small negatives.
    return if (x < 0 && !s.startsWith("-")) "-$s" else s
}

/** Swift's Double.rounded(): half away from zero. */
fun roundAway(x: Double): Double = if (x >= 0) floor(x + 0.5) else -floor(-x + 0.5)

object When {
    fun now(): Instant = Instant.now()
    fun ms(since: Long): Int = (System.currentTimeMillis() - since).toInt()

    /** "2:14 AM" today, "Tue 2:14 AM" otherwise. */
    fun short(d: Instant): String {
        val z = ZoneId.systemDefault()
        val local = d.atZone(z)
        val today = LocalDate.now(z) == local.toLocalDate()
        return DateTimeFormatter.ofPattern(if (today) "h:mm a" else "EEE h:mm a", Locale.US).format(local)
    }

    /** "12 min ago", "3 h ago", "2 days ago". */
    fun age(d: Instant, now: Instant = Instant.now()): String {
        val s = max(0.0, (now.toEpochMilli() - d.toEpochMilli()) / 1000.0)
        if (s < 90) return "just now"
        if (s < 3600) return "${(s / 60).toInt()} min ago"
        if (s < 86_400 * 2) return "${(s / 3600).toInt()} h ago"
        return "${(s / 86_400).toInt()} days ago"
    }

    fun parse(s: String?): Instant? {
        if (s.isNullOrEmpty()) return null
        try { return OffsetDateTime.parse(s).toInstant() } catch (_: Exception) {}
        try { return Instant.parse(s) } catch (_: Exception) {}
        // CO-OPS "2026-11-27 06:24" in GMT
        try { return LocalDateTime.parse(s, DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm")).toInstant(ZoneOffset.UTC) } catch (_: Exception) {}
        return null
    }

    fun iso(d: Instant = Instant.now()): String = DateTimeFormatter.ISO_OFFSET_DATE_TIME.format(d.atOffset(ZoneOffset.UTC).withNano(0))
}

val JSON = Json { ignoreUnknownKeys = true; explicitNulls = false; coerceInputValues = true; isLenient = true; encodeDefaults = true }

// MARK: - Geometry (small areas: equirectangular metres are accurate to well under 1%)

data class Pt(val x: Double, val y: Double)

object Geo {
    fun inRing(p: Pt, ring: List<Pt>): Boolean {
        var inside = false
        var j = ring.size - 1
        for (i in ring.indices) {
            val a = ring[i]; val b = ring[j]
            if ((a.y > p.y) != (b.y > p.y) && p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x) inside = !inside
            j = i
        }
        return inside
    }

    /** Metres between two lon/lat points. */
    fun dist(a: Pt, b: Pt): Double {
        val k = cos((a.y + b.y) / 2 * Math.PI / 180)
        val dx = (a.x - b.x) * 111_320 * k
        val dy = (a.y - b.y) * 110_540
        return sqrt(dx * dx + dy * dy)
    }

    /** Metres from a point to a polyline. */
    fun distToLine(p: Pt, line: List<Pt>): Double {
        if (line.size < 2) return line.firstOrNull()?.let { dist(p, it) } ?: Double.POSITIVE_INFINITY
        val k = cos(p.y * Math.PI / 180)
        var best = Double.POSITIVE_INFINITY
        for (i in 0 until line.size - 1) {
            val ax = (line[i].x - p.x) * 111_320 * k; val ay = (line[i].y - p.y) * 110_540
            val bx = (line[i + 1].x - p.x) * 111_320 * k; val by = (line[i + 1].y - p.y) * 110_540
            val dx = bx - ax; val dy = by - ay
            val l2 = dx * dx + dy * dy
            val t = if (l2 > 0) max(0.0, min(1.0, -(ax * dx + ay * dy) / l2)) else 0.0
            val cx = ax + t * dx; val cy = ay + t * dy
            best = min(best, sqrt(cx * cx + cy * cy))
        }
        return best
    }

    fun miles(m: Double): String {
        val mi = m / 1609.344
        return if (mi < 0.1) "${(m * 3.28084 / 10).toInt() * 10} ft" else (if (mi < 10) fmt(mi, 1) else fmt(mi, 0)) + " mi"
    }

    fun bearing(from: Pt, to: Pt): String {
        val k = cos(from.y * Math.PI / 180)
        val ang = atan2((to.x - from.x) * k, to.y - from.y) * 180 / Math.PI
        val dirs = listOf("north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest")
        return dirs[(((ang + 360) % 360 + 22.5) / 45).toInt() % 8]
    }
}

// MARK: - Pack records (same JSON as the iPhone bundle, built by tools/*.py)

@Serializable
data class Region(val id: String, val name: String, val bbox: List<Double>, val state: String = "") {
    fun contains(lon: Double, lat: Double, pad: Double = 0.0) =
        lon >= bbox[0] - pad && lon <= bbox[2] + pad && lat >= bbox[1] - pad && lat <= bbox[3] + pad
    val center: Pt get() = Pt((bbox[0] + bbox[2]) / 2, (bbox[1] + bbox[3]) / 2)
}

@Serializable
data class Preset(
    val id: String, val name: String, val region: String, val lon: Double, val lat: Double,
    val zone: String? = null, val county: String? = null,
    /** USGS EPQS 1 m lidar ground pinned when the place was picked: the same value online and offline. */
    val ground_1m: Double? = null, val ground_at: String? = null, val address: String? = null,
)

@Serializable data class FileInfo(val fetched: String? = null, val source: String? = null, val bytes: Long = 0)

@Serializable
data class Manifest(val version: Int = 1, val regions: List<Region> = emptyList(), val presets: List<Preset> = emptyList(),
                    val files: Map<String, FileInfo> = emptyMap(), val total_mb: Double = 0.0)

enum class Risk(val title: String, val order: Int) {
    floodway("HIGH RISK · FLOODWAY", 5), high("HIGH RISK", 4), high_coastal("HIGH RISK · COASTAL WAVES", 6),
    moderate("MODERATE RISK", 3), minimal("MINIMAL RISK", 1), undetermined("RISK NOT DETERMINED", 2), water("OPEN WATER", 0);
    companion object { fun of(s: String?) = entries.firstOrNull { it.name == s } ?: undetermined }
}

class Zone(
    val zone: String, val subtype: String, val risk: Risk, val bfe: Double?, val depth: Double?, val datum: String,
    val rings: List<List<Pt>>, val minX: Double, val minY: Double, val maxX: Double, val maxY: Double,
) {
    fun contains(p: Pt): Boolean {
        if (p.x < minX || p.x > maxX || p.y < minY || p.y > maxY) return false
        val outer = rings.firstOrNull() ?: return false
        if (!Geo.inRing(p, outer)) return false
        for (h in rings.drop(1)) if (Geo.inRing(p, h)) return false
        return true
    }
}

class BFELine(val elev: Double, val datum: String, val pts: List<Pt>)

class ElevGrid(val w: Int, val h: Int, val bbox: List<Double>, val scale: Double, val resM: Int, val fetched: Instant?, val source: String, val data: ShortArray) {
    /** Bilinear sample in feet NAVD88; null outside the grid or on no-data. */
    fun sample(lon: Double, lat: Double): Double? {
        val fx = (lon - bbox[0]) / (bbox[2] - bbox[0]) * w - 0.5
        val fy = (bbox[3] - lat) / (bbox[3] - bbox[1]) * h - 0.5
        if (fx < -0.5 || fy < -0.5 || fx > w - 0.5 || fy > h - 0.5) return null
        val x0 = max(0, min(w - 2, floor(fx).toInt())); val y0 = max(0, min(h - 2, floor(fy).toInt()))
        val tx = min(1.0, max(0.0, fx - x0)); val ty = min(1.0, max(0.0, fy - y0))
        val v00 = data[y0 * w + x0]; val v01 = data[y0 * w + x0 + 1]; val v10 = data[(y0 + 1) * w + x0]; val v11 = data[(y0 + 1) * w + x0 + 1]
        if (listOf(v00, v01, v10, v11).any { it == Short.MIN_VALUE }) return null
        val a = v00 * (1 - tx) * (1 - ty) + v01 * tx * (1 - ty)
        val b = v10 * (1 - tx) * ty + v11 * tx * ty
        return (a + b) * scale
    }
}

class Outline(var water: List<List<List<Pt>>> = emptyList(), var roads: List<Pair<String, List<Pt>>> = emptyList(), var county: List<List<Pt>> = emptyList())

@Serializable data class ElevCheck(val n: Int = 0, val median_abs_ft: Double = 0.0, val p90_abs_ft: Double = 0.0)

/** Everything the app knows about one region, loaded from the pack. */
class RegionData(
    val region: Region, val zones: List<Zone>, val bfe: List<BFELine>, val elev: ElevGrid?, val outline: Outline,
    val zonesFetched: Instant?, val zonesSource: String, val elevCheck: ElevCheck?,
) {
    /** Several polygons can overlap at edges; the highest-risk one wins. */
    fun zone(p: Pt): Zone? = zones.filter { it.contains(p) }.maxByOrNull { it.risk.order }
}

// MARK: - Snapshot feeds (also refreshed live by Live.kt)

/** [time, value] pairs as written by the pack builder. */
@Serializable(with = TVSerializer::class)
data class TV(val t: String, val v: Double) { val date: Instant? get() = When.parse(t) }

object TVSerializer : KSerializer<TV> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("TV")
    override fun deserialize(decoder: Decoder): TV {
        val a = (decoder as JsonDecoder).decodeJsonElement().jsonArray
        return TV(a[0].jsonPrimitive.content, a[1].jsonPrimitive.doubleOrNull ?: 0.0)
    }
    override fun serialize(encoder: Encoder, value: TV) {
        (encoder as JsonEncoder).encodeJsonElement(JsonArray(listOf(JsonPrimitive(value.t), JsonPrimitive(value.v))))
    }
}

@Serializable(with = HiLoSerializer::class)
data class HiLo(val t: String, val v: Double, val type: String) { val date: Instant? get() = When.parse(t) }

object HiLoSerializer : KSerializer<HiLo> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("HiLo")
    override fun deserialize(decoder: Decoder): HiLo {
        val a = (decoder as JsonDecoder).decodeJsonElement().jsonArray
        return HiLo(a[0].jsonPrimitive.content, a[1].jsonPrimitive.doubleOrNull ?: 0.0, a.getOrNull(2)?.jsonPrimitive?.content ?: "")
    }
    override fun serialize(encoder: Encoder, value: HiLo) {
        (encoder as JsonEncoder).encodeJsonElement(JsonArray(listOf(JsonPrimitive(value.t), JsonPrimitive(value.v), JsonPrimitive(value.type))))
    }
}

@Serializable data class Categories(val action: Double? = null, val minor: Double? = null, val moderate: Double? = null, val major: Double? = null)
@Serializable data class Impact(val stage: Double = 0.0, val text: String = "")
@Serializable data class Crest(val time: String = "", val stage: Double = 0.0) { val date: Instant? get() = When.parse(time) }
@Serializable data class Series(val issued: String? = null, val data: List<TV> = emptyList())

enum class FloodCategory(val raw: String, val label: String, val rank: Int) {
    none("no_flooding", "No flooding", 0), action("action", "Action stage", 1), minor("minor", "Minor flooding", 2),
    moderate("moderate", "Moderate flooding", 3), major("major", "Major flooding", 4), unknown("unknown", "No flood stages set", -1);
    companion object {
        fun of(raw: String?) = entries.firstOrNull { it.raw == raw } ?: unknown
        fun maxOf(a: FloodCategory, b: FloodCategory) = if (a.rank >= b.rank) a else b
    }
}

@Serializable
data class Gauge(
    val lid: String, val name: String = "", val lat: Double = 0.0, val lon: Double = 0.0, val wfo: String? = null, val unit: String = "ft",
    val categories: Categories = Categories(), val navd88_offset: Double? = null, val datum_method: String = "", val tidal: Boolean = false,
    val impacts: List<Impact> = emptyList(), val crests: List<Crest> = emptyList(),
    val observed: Series = Series(), val forecast: Series = Series(),
    val obs_category: String? = null, val fcst_category: String? = null,
) {
    val latest: TV? get() = observed.data.lastOrNull()
    /** Highest forecast point from now on (past forecast points are ignored). */
    fun crest(now: Instant = Instant.now()): TV? {
        val cut = now.minusSeconds(1800)
        return forecast.data.filter { (it.date ?: Instant.MIN) >= cut }.maxByOrNull { it.v }
    }
    fun category(stage: Double?): FloodCategory {
        val s = stage ?: return FloodCategory.unknown
        val c = categories
        if (c.action == null && c.minor == null) return FloodCategory.unknown
        c.major?.let { if (s >= it) return FloodCategory.major }
        c.moderate?.let { if (s >= it) return FloodCategory.moderate }
        c.minor?.let { if (s >= it) return FloodCategory.minor }
        c.action?.let { if (s >= it) return FloodCategory.action }
        return FloodCategory.none
    }
    val worst: FloodCategory get() = FloodCategory.maxOf(category(latest?.v), category(crest()?.v))
    /** Water surface in feet NAVD88 for a stage, when the gauge datum is known. */
    fun navd88(stage: Double): Double? = navd88_offset?.let { stage + it }
}

@Serializable
data class GaugeFile(val fetched: String = "", val source: String = "", val regions: Map<String, List<String>> = emptyMap(), val gauges: Map<String, Gauge> = emptyMap())

@Serializable
data class TideStation(
    val id: String, val name: String = "", val regions: List<String> = emptyList(), val lat: Double = 0.0, val lon: Double = 0.0,
    val datum: String = "", val thresholds_navd88: Map<String, Double> = emptyMap(), val mhhw_navd88: Double? = null,
    val observed: List<TV> = emptyList(), val hilo: List<HiLo> = emptyList(), val error: String? = null,
) {
    val nextHigh: HiLo? get() = hilo.firstOrNull { it.type == "H" && (it.date ?: Instant.MIN) > Instant.now() }
    fun category(v: Double): FloodCategory {
        val t = thresholds_navd88
        t["nws_major"]?.let { if (v >= it) return FloodCategory.major }
        t["nws_moderate"]?.let { if (v >= it) return FloodCategory.moderate }
        t["nws_minor"]?.let { if (v >= it) return FloodCategory.minor }
        return if (t.isEmpty()) FloodCategory.unknown else FloodCategory.none
    }
}

@Serializable data class TideFile(val fetched: String = "", val source: String = "", val stations: List<TideStation> = emptyList())

@Serializable
data class NWSAlert(
    val id: String, val event: String = "", val severity: String? = null, val urgency: String? = null,
    val headline: String = "", val area: String = "", val ugc: List<String> = emptyList(),
    val sent: String? = null, val effective: String? = null, val onset: String? = null, val expires: String? = null, val ends: String? = null,
    val sender: String = "", val description: String = "", val instruction: String = "",
) {
    val endDate: Instant? get() = When.parse(ends) ?: When.parse(expires)
    val isFlood: Boolean get() = event.contains("flood", ignoreCase = true)
    val active: Boolean get() = (endDate ?: Instant.MAX) > Instant.now()
}

@Serializable data class AlertFile(val fetched: String = "", val source: String = "", val alerts: List<NWSAlert> = emptyList())

@Serializable
data class Shelter(
    val id: Long, val name: String = "Shelter", val address: String = "", val city: String = "", val state: String? = null, val zip: String? = null,
    val lat: Double, val lon: Double, val open: Boolean = false, val status: String? = null, val capacity: Double? = null,
    val ada: String? = null, val wheelchair: String? = null, val pets: String? = null, val generator: String? = null,
    val fp100: String? = null, val fp500: String? = null, val surge: String? = null,
    val org: String = "", val region: String = "",
    // Flood check of the site itself (tools/annotate_shelters.py, docs/PACK_FORMAT.md); null = not checked.
    val fld_zone: String? = null, val zone_sub: String? = null, val zone_risk: String? = null,
    val ground_1m: Double? = null, val bfe: Double? = null, val depth100: Double? = null,
) {
    /** In a FEMA high-risk zone (A/AE/AO/VE/floodway) on the pack's flood map. */
    val inFloodZone: Boolean get() = zone_risk in setOf("high", "floodway", "high_coastal")
    /** In a high-risk zone, or FEMA's own shelter record says floodplain/surge. */
    val inFloodplain: Boolean get() = inFloodZone || fp100 == "YES" || surge == "YES"
    /** "⚠ in flood zone AE" or null. */
    val zoneWarning: String? get() {
        val z = fld_zone
        if (!inFloodZone || z == null) return if (fp100 == "YES" || surge == "YES") "⚠ FEMA lists this site in a flood or surge area" else null
        val d = depth100?.let { if (it > 0.05) ", about ${fmt(it, 1)} ft deep in a 100-year flood" else "" } ?: ""
        return "⚠ in flood zone $z${if ((zone_sub ?: "").uppercase().contains("FLOODWAY")) " (floodway)" else ""}$d"
    }
    val orgName: String? get() = if (org.isBlank()) null else capitalized(org)
    val pt: Pt get() = Pt(lon, lat)
    val title: String get() = capitalized(name)
    val addressLine: String get() = listOf(capitalized(address), capitalized(city), state ?: "").filter { it.isNotBlank() }.joinToString(", ")
}

/** Swift's String.capitalized: first letter of every word upper case, the rest lower case. */
fun capitalized(s: String): String {
    val sb = StringBuilder(s.length)
    var start = true
    for (c in s) {
        if (c.isLetterOrDigit()) { sb.append(if (start) c.uppercaseChar() else c.lowercaseChar()); start = false }
        else { sb.append(c); start = c.isWhitespace() || c == '-' || c == '(' || c == '/' }
    }
    return sb.toString()
}

@Serializable data class ShelterFile(val fetched: String = "", val source: String = "", val shelters: List<Shelter> = emptyList(), val open_now: Int = 0)

@Serializable
data class Guidance(val source: String = "", val now: List<String> = emptyList(), val facts: List<String> = emptyList(), val driving: List<String> = emptyList(),
                    val trapped: List<String> = emptyList(), val water: List<String> = emptyList()) {
    val all: List<String> get() = now + facts + driving + trapped + water
}

// MARK: - National layers (whole-USA map)

@Serializable
data class NatAlert(val event: String = "", val sig: String = "", val wfo: String? = null, val ends: String? = null, val issued: String? = null,
                    val rings: List<List<List<Double>>> = emptyList())

@Serializable
data class NatGauge(val lid: String = "", val status: String = "", val name: String = "", val state: String? = null, val obstime: String? = null,
                    val observed: Double? = null, val units: String? = null, val flood: Double? = null, val moderate: Double? = null,
                    val major: Double? = null, val lat: Double = 0.0, val lon: Double = 0.0) {
    val category: FloodCategory get() = FloodCategory.of(status)
}

@Serializable data class NationalFile(val fetched: String = "", val source: String = "", val alerts: List<NatAlert> = emptyList(), val gauges: List<NatGauge> = emptyList())

fun abs1(x: Double) = abs(x)
