package com.viabox.floodmap

import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.abs

// MARK: - What the water could do at one spot (port of ios/FloodMap/Flood.swift)

data class GroundElev(
    val ft: Double,
    val source: String,       // "USGS 1 m lidar (EPQS), pinned ..." / "offline USGS 3DEP grid, 15 m"
    val live: Boolean,
    val fetched: Instant?,
    val note: String,
    /** Set when a 1 m lidar value replaced the offline grid for this spot: the grid's value, shown as "updated". */
    val updatedFrom: Double? = null,
)

data class BFEInfo(val ft: Double, val method: String)

enum class ScenarioKind(val tab: String) { base("100-yr"), forecast("Forecast"), now("Now"), record("Record") }

data class Scenario(
    val kind: ScenarioKind, val title: String, val waterNAVD: Double?, val depthFt: Double?,
    val method: String, val uncertainty: String, val source: String, val asOf: Instant?,
)

data class GaugeNear(val gauge: Gauge, val meters: Double)

data class FloodReport(
    val point: Pt, val label: String, val region: Region?, val zone: Zone?, val ground: GroundElev?, val bfe: BFEInfo?,
    val scenarios: List<Scenario>, val gauges: List<GaugeNear>, val zonesFetched: Instant?, val zonesSource: String,
) {
    fun scenario(k: ScenarioKind) = scenarios.firstOrNull { it.kind == k }
    val risk: Risk? get() = zone?.risk
}

object Flood {
    const val disclaimer = "Estimates for awareness, not an official forecast. Follow evacuation orders from local officials."

    fun zoneMeaning(z: Zone?): String {
        if (z == null) return "No FEMA flood zone data here."
        val zone = z.zone.uppercase(); val sub = z.subtype.uppercase()
        if (z.risk == Risk.floodway) return "Regulatory floodway: the river channel and nearby land that carry the deepest, fastest floodwater."
        if (zone.startsWith("V")) return "Coastal high-hazard area: 1% chance of flooding each year, with waves 3 ft or higher."
        if (zone == "AO") return "Shallow flooding (sheet flow): 1% chance each year${z.depth?.let { ", about ${Depth.feet(it)} deep" } ?: ""}."
        if (zone == "A") return "High-risk area: 1% chance of flooding each year. FEMA has not set a flood elevation here."
        if (zone.startsWith("A")) return "Special Flood Hazard Area: 1% chance of flooding each year, about 26% over a 30-year mortgage."
        if (zone == "X" && sub.contains("0.2")) return "0.2% annual chance (500-year) flood area, or 100-year flooding under 1 ft deep."
        if (zone == "X") return "Minimal flood hazard on FEMA's map. Not zero: FEMA says more than 25% of flood insurance claims come from outside high-risk zones."
        if (zone == "D") return "Possible but undetermined flood hazard: FEMA has not studied this area."
        if (zone == "OPEN WATER") return "Open water."
        return "FEMA zone ${z.zone}."
    }

    /** FEMA BFE at a point: the polygon's static BFE (coastal maps), else interpolated between the two nearest
     *  BFE lines with different elevations (riverine maps), the way a FIRM is read by hand. */
    fun bfe(p: Pt, zone: Zone?, lines: List<BFELine>): BFEInfo? {
        val z = zone ?: return null
        if (!(z.zone.uppercase().startsWith("A") || z.zone.uppercase().startsWith("V"))) return null
        z.bfe?.let { return BFEInfo(it, "FEMA base flood elevation ${fmt(it, 0)} ft ${z.datum} for this zone") }
        if (lines.isEmpty()) return null
        val ds = lines.map { Geo.distToLine(p, it.pts) to it.elev }.sortedBy { it.first }
        val first = ds.first()
        if (first.first >= 1500) return null
        for (s in ds.drop(1)) {
            if (s.first > 800 || abs(s.second - first.second) > 3) break
            if (s.second != first.second) {
                val e = first.second + (s.second - first.second) * first.first / (first.first + s.first)
                return BFEInfo(e, "Interpolated between FEMA BFE lines ${fmt(first.second, 0)} ft (${fmt(first.first, 0)} m away) and ${fmt(s.second, 0)} ft (${fmt(s.first, 0)} m away), NAVD88")
            }
        }
        return BFEInfo(first.second, "Nearest FEMA BFE line, ${fmt(first.second, 0)} ft NAVD88, ${fmt(first.first, 0)} m away")
    }

    const val bathtub = "Bathtub estimate: assumes the water surface at the gauge is level all the way to you. It ignores the river's slope, levees, flood walls, pumps and storm drains, so the real depth can be several feet higher or lower."

    fun groundNote(g: GroundElev?): String {
        if (g == null) return ""
        val upd = g.updatedFrom?.let { " Updated online: the offline grid said ${fmt(it, 1)} ft." } ?: ""
        return "Ground ${fmt(g.ft, 1)} ft NAVD88 from ${g.source} (${g.note}).$upd"
    }

    private fun dayLine(d: Instant) = DateTimeFormatter.ofPattern("MMM d, yyyy", Locale.US).format(d.atZone(ZoneId.systemDefault()))

    fun report(p: Pt, label: String, data: RegionData?, gauges: GaugeFile?, liveGround: GroundElev?): FloodReport {
        val t0 = System.currentTimeMillis()
        val zone = data?.zone(p)
        var ground = liveGround
        if (ground == null && data != null) {
            val e = data.elev?.sample(p.x, p.y)
            if (e != null) {
                val c = data.elevCheck
                ground = GroundElev(e, "offline USGS 3DEP grid, ${data.elev.resM} m", false, data.elev.fetched,
                    c?.let { "measured vs 1 m lidar here: median ${fmt(it.median_abs_ft, 1)} ft off, 90% within ${fmt(it.p90_abs_ft, 1)} ft" } ?: "error not measured")
            }
        }
        val bfe = bfe(p, zone, data?.bfe ?: emptyList())
        val sc = mutableListOf<Scenario>()
        val src = data?.zonesSource ?: "FEMA NFHL"
        val baseTitle = "FEMA 100-year flood (1% chance each year)"

        // 1. FEMA 1%-annual-chance flood
        if (zone != null && zone.zone.uppercase() == "AO" && zone.depth != null) {
            val d = zone.depth
            sc += Scenario(ScenarioKind.base, baseTitle, null, d, "FEMA zone AO depth: ${Depth.feet(d)} of shallow flooding.",
                "FEMA's mapped average depth for the zone.", src, data?.zonesFetched)
        } else if (bfe != null && ground != null) {
            sc += Scenario(ScenarioKind.base, baseTitle, bfe.ft, bfe.ft - ground.ft,
                "Depth = flood elevation − ground. ${bfe.method}. ${groundNote(ground)}",
                "FEMA models the water level; ground comes from USGS lidar. Depth at your door can differ by a foot or more (curbs, steps, basements, fill).",
                src, data?.zonesFetched)
        } else {
            val why = when {
                zone == null -> if (data == null) "This spot is outside the offline map pack." else "No FEMA flood zone polygon covers this spot."
                zone.risk == Risk.moderate || zone.risk == Risk.minimal -> "FEMA does not set a flood elevation outside high-risk zones, so no depth is computed here."
                ground == null -> "No ground elevation for this spot."
                else -> "FEMA has not set a flood elevation here (zone ${zone.zone})."
            }
            sc += Scenario(ScenarioKind.base, baseTitle, null, null, why, "", src, data?.zonesFetched)
        }

        // 2-4. Gauge-based bathtub estimates: nearest gauge with a known datum. River gauges within 3 km,
        // tidal gauges within 25 km and only for low ground (tides cannot reach a hilltop).
        val all = gauges?.gauges?.values?.toList() ?: emptyList()
        val near = all.map { GaugeNear(it, Geo.dist(p, Pt(it.lon, it.lat))) }.sortedBy { it.meters }
        val usable = near.filter { n ->
            if (n.gauge.navd88_offset == null) false
            else if (n.gauge.tidal) n.meters <= 25_000 && (ground?.ft ?: 99.0) < 20
            else n.meters <= 3_000
        }
        fun gaugeScenario(kind: ScenarioKind, title: String, pick: (Gauge) -> TV?, what: (Gauge, TV) -> String): Scenario {
            val g = ground ?: return Scenario(kind, title, null, null, "No ground elevation for this spot.", "", "", null)
            for (n in usable) {
                val v = pick(n.gauge) ?: continue
                val w = n.gauge.navd88(v.v) ?: continue
                return Scenario(kind, title, w, w - g.ft,
                    "${what(n.gauge, v)} at ${n.gauge.name} (${Geo.miles(n.meters)} away) = water at ${fmt(w, 1)} ft NAVD88 (${n.gauge.datum_method}). ${groundNote(g)}",
                    bathtub, "NOAA NWPS gauge ${n.gauge.lid}", v.date)
            }
            val why = if (usable.isEmpty()) "No river gauge within 2 miles (or tidal gauge within 15 miles) whose datum can be tied to ground level."
            else "The nearby gauges have no ${if (kind == ScenarioKind.forecast) "current forecast" else if (kind == ScenarioKind.record) "record crest" else "reading"}."
            return Scenario(kind, title, null, null, why, "", "", null)
        }
        sc += gaugeScenario(ScenarioKind.forecast, "NWS forecast crest (next days)", { it.crest() }) { _, v -> "Forecast crest ${fmt(v.v, 1)} ft on ${v.date?.let { When.short(it) } ?: v.t}" }
        sc += gaugeScenario(ScenarioKind.now, "Water level now", { it.latest }) { _, v -> "Latest reading ${fmt(v.v, 1)} ft (${v.date?.let { When.age(it) } ?: v.t})" }
        sc += gaugeScenario(ScenarioKind.record, "Record flood crest", { g -> g.crests.maxByOrNull { it.stage }?.let { TV(it.time, it.stage) } }) { _, v ->
            "Record crest ${fmt(v.v, 2)} ft on ${v.date?.let { dayLine(it) } ?: v.t}"
        }

        val r = FloodReport(p, label, data?.region, zone, ground, bfe, sc, near.take(6), data?.zonesFetched, src)
        val base = r.scenario(ScenarioKind.base)?.depthFt
        flog.notice("[Flood] report $label ${fmt(p.y, 5)},${fmt(p.x, 5)} region=${data?.region?.id ?: "none"} zone=${zone?.zone ?: "none"} ${zone?.subtype ?: ""} ground=${ground?.let { fmt(it.ft, 1) } ?: "?"} [${ground?.source ?: "-"}] bfe=${bfe?.let { fmt(it.ft, 1) } ?: "-"} depth100=${base?.let { fmt(it, 1) } ?: "-"} in ${When.ms(t0)} ms")
        return r
    }
}
