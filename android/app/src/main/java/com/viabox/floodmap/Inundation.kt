package com.viabox.floodmap

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject

/** Stage-indexed inundation libraries (docs/PACK_FORMAT.md §13): NOAA OCM coastal inundation by ft above MHHW, NWS
 *  flood inundation libraries per river gauge. For every road edge of a county graph the pack stores the lowest
 *  library level at which the edge is under water (255 never, 254 outside the library). Port of Inundation.swift. */
class InundSource(
    val id: String, val kind: String, val name: String, val gauge: String, val station: String, val levelUnit: String,
    val mhhwStage: Double?,       // coastal: gauge stage of MHHW (level = stage - mhhwStage)
    val gaugeZero: Double?,       // riverine elevation libraries: level = stage + gaugeZero
    val levels: List<Double>, val missing: List<Double>,
    val edgeLevel: ByteArray, val lowLevel: ByteArray?,
    val images: Map<String, String>, val imageBbox: List<Double>, val fetched: String,
)

class InundCounty(val rid: String, val sources: List<InundSource>)

/** The level each source is at right now: the higher of the gauge's latest reading and its forecast crest. */
class InundState(val source: InundSource, val water: Double?, val index: Int /* -1 = below the lowest mapped level */, val gaugeText: String) {
    val levelText: String get() {
        if (index < 0) return "below the lowest mapped level"
        val v = source.levels[index]
        return if (source.kind == "coastal") "${fmt(v, 0)} ft above MHHW" else "${fmt(v, 1)} ft"
    }
    val label: String get() = if (source.kind == "coastal") "NOAA coastal inundation map" else "NWS flood inundation map"
    /** Image for the current level (coastal key = the level in ft, riverine key = the level index). */
    val imageFile: String? get() {
        if (index < 0) return null
        val key = if (source.kind == "coastal") source.levels[index].toInt().toString() else index.toString()
        return source.images[key]
    }
}

object Inundation {
    fun load(rid: String): InundCounty? {
        val j = Pack.text("inund_$rid.json")?.let { try { JSON.parseToJsonElement(it).jsonObject } catch (e: Exception) { null } } ?: return null
        val srcs = j["sources"] as? JsonArray ?: return null
        fun str(o: JsonObject, k: String) = (o[k] as? JsonPrimitive)?.contentOrNull ?: ""
        fun num(o: JsonObject, k: String) = (o[k] as? JsonPrimitive)?.doubleOrNull
        fun nums(o: JsonObject, k: String) = (o[k] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.doubleOrNull } ?: emptyList()
        val out = srcs.mapNotNull { e ->
            val s = e as? JsonObject ?: return@mapNotNull null
            val edges = (s["edges_file"] as? JsonPrimitive)?.contentOrNull?.let { Pack.bytes(it) } ?: return@mapNotNull null
            InundSource(str(s, "id"), str(s, "kind"), str(s, "name"), str(s, "gauge"), str(s, "station"), str(s, "level_unit"),
                num(s, "mhhw_stage"), num(s, "gauge_zero"), nums(s, "levels"), nums(s, "missing_levels"),
                edges, (s["lowlying_file"] as? JsonPrimitive)?.contentOrNull?.let { Pack.bytes(it) },
                (s["images"] as? JsonObject)?.mapValues { (it.value as? JsonPrimitive)?.contentOrNull ?: "" } ?: emptyMap(),
                nums(s, "image_bbox"), str(s, "fetched"))
        }
        flog.notice("[Flood] inundation library $rid: ${out.joinToString(", ") { "${it.id}(${it.levels.size} levels, gauge ${it.gauge})" }}")
        return if (out.isEmpty()) null else InundCounty(rid, out)
    }

    /** Current level per source from the gauges the app has (live or saved). */
    fun states(c: InundCounty, gauges: Map<String, Gauge>?, now: java.time.Instant = java.time.Instant.now()): List<InundState> = c.sources.map { s ->
        val g = gauges?.get(s.gauge)
        val latest = g?.latest?.v; val crest = g?.crest(now)?.v
        val stage = listOfNotNull(latest, crest).maxOrNull()
        val water = stage?.let { st ->
            if (s.kind == "coastal" && s.mhhwStage != null) st - s.mhhwStage
            else if (s.gaugeZero != null) st + s.gaugeZero
            else st
        }
        var idx = -1
        val first = s.levels.firstOrNull()
        if (water != null && first != null && water > first - 0.5) {
            idx = s.levels.indexOfFirst { it >= water - 0.05 }.let { if (it < 0) s.levels.size - 1 else it }
        }
        val which = if ((crest ?: Double.NEGATIVE_INFINITY) >= (latest ?: Double.NEGATIVE_INFINITY)) "forecast" else "now"
        val gname = g?.name?.split(" (")?.first() ?: s.gauge
        val gtext = stage?.let { "$gname $which ${fmt(it, 1)} ft" } ?: "${s.gauge}: no reading"
        InundState(s, water, idx, gtext)
    }
}
