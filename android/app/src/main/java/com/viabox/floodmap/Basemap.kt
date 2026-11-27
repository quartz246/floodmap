package com.viabox.floodmap

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

/** OSM vector basemap for MapLibre: Protomaps "dark" layers over the same local PMTiles archives as the iPhone
 *  (national z0-7 + county z0-14, served straight from the APK assets), local glyphs and sprites, so online and
 *  offline look the same. Never tile.openstreetmap.org. Flood overlays are GeoJSON / raster sources on top. */
object Basemap {
    const val attribution = "© OpenStreetMap contributors · Protomaps · FEMA NFHL"
    const val femaExport = "https://hazards.fema.gov/arcgis/rest/services/public/NFHL/MapServer/export"

    @Volatile var ready = false
        private set

    private val dir: java.io.File get() = java.io.File(Pack.ctx.filesDir, "basemap")

    /** MapLibre reads PMTiles with file:// random access, the same way as on the iPhone: the archives in the APK are
     *  copied once into app storage (64 MB, about a second; again only when the APK's copy changes size). */
    fun prepare() {
        val t0 = System.currentTimeMillis()
        val d = dir.apply { mkdirs() }
        var copied = 0L
        for (n in (Pack.ctx.assets.list("basemap") ?: emptyArray()).filter { it.endsWith(".pmtiles") }) {
            val f = java.io.File(d, n)
            val size = try { Pack.ctx.assets.openFd("basemap/$n").use { it.length } } catch (e: Exception) { -1L }
            if (f.exists() && f.length() == size) continue
            val tmp = java.io.File(d, "$n.tmp")
            Pack.ctx.assets.open("basemap/$n").use { i -> tmp.outputStream().use { o -> copied += i.copyTo(o, 1 shl 16) } }
            tmp.renameTo(f)
        }
        ready = true
        flog.notice("[Flood] basemap archives ready in app storage (${copied / 1024 / 1024} MB copied) in ${When.ms(t0)} ms")
    }

    /** PMTiles archives on the phone: national first, then counties (a downloaded county pack wins over the built-in one). */
    fun archives(): List<Pair<String, String>> {
        val out = ArrayList<Pair<String, String>>()
        val us = java.io.File(dir, "basemap_us.pmtiles")
        if (us.exists()) out.add("us" to "pmtiles://file://${us.absolutePath}")
        for (c in Counties.list) {
            val n = "basemap_c${c.fips}.pmtiles"
            val f = Pack.extraDirs.map { java.io.File(it, n) }.firstOrNull { it.exists() } ?: java.io.File(dir, n).takeIf { it.exists() }
            if (f != null) out.add("c${c.fips}" to "pmtiles://file://${f.absolutePath}")
        }
        return out
    }

    private fun empty(): JsonObject = buildJsonObject { put("type", "FeatureCollection"); putJsonArray("features") {} }
    private fun geo(id: String) = id to buildJsonObject { put("type", "geojson"); put("data", empty()) }

    private fun femaRaster(z: Int, px: Int) = buildJsonObject {
        put("type", "raster")
        putJsonArray("tiles") { add(JsonPrimitive("$femaExport?bbox={bbox-epsg-3857}&bboxSR=3857&imageSR=3857&size=$px,$px&format=png32&transparent=true&layers=show:28&f=image")) }
        put("tileSize", 256); put("minzoom", z); put("maxzoom", if (z >= 14) 18 else z)
        put("attribution", "FEMA NFHL")
    }

    private fun layer(id: String, type: String, source: String, minzoom: Double? = null, maxzoom: Double? = null,
                      filter: JsonElement? = null, paint: JsonObject = JsonObject(emptyMap()), layout: JsonObject? = null) = buildJsonObject {
        put("id", id); put("type", type); put("source", source)
        minzoom?.let { put("minzoom", it) }; maxzoom?.let { put("maxzoom", it) }
        filter?.let { put("filter", it) }
        put("paint", paint)
        layout?.let { put("layout", it) }
    }

    private fun arr(vararg x: Any): JsonArray = buildJsonArray {
        for (v in x) add(when (v) { is JsonElement -> v; is Number -> JsonPrimitive(v); else -> JsonPrimitive(v.toString()) })
    }

    // Same colours as the iPhone app (MapView.swift Palette).
    val riskColor = arr("match", arr("get", "k"), "high_coastal", "#994DFF", "floodway", "#0D4DFF", "high", "#338CFF", "moderate", "#FFB31A", "undetermined", "#808080", "#999999")
    val catColor = arr("match", arr("get", "c"), "major", "#C740FF", "moderate", "#FF3333", "minor", "#FF8C00", "action", "#FFD900", "no_flooding", "#33CC4D", "#999999")
    val sigColor = arr("match", arr("get", "sig"), "W", "#FF3B30", "Y", "#FF9E1A", "#FFE633")

    fun styleJson(): String {
        val t0 = System.currentTimeMillis()
        val base = JSON.parseToJsonElement(Pack.ctx.assets.open("basemap/protomaps_dark_layers.json").use { it.readBytes() }.toString(Charsets.UTF_8)).jsonObject
        val layers = base["layers"]!!.jsonArray
        val arch = archives()
        val sources = LinkedHashMap<String, JsonElement>()
        val out = ArrayList<JsonElement>()
        arch.forEachIndexed { i, (id, url) ->
            sources["osm_$id"] = buildJsonObject { put("type", "vector"); put("url", url); put("attribution", base["attribution"]?.jsonPrimitive?.content ?: "") }
            for (l in layers) {
                val lo = l.jsonObject
                if (lo["type"]?.jsonPrimitive?.content == "background") { if (i == 0) out.add(lo); continue }
                val m = lo.toMutableMap()
                m["id"] = JsonPrimitive("${id}_${lo["id"]!!.jsonPrimitive.content}")
                m["source"] = JsonPrimitive("osm_$id")
                if (id == "us") { if (lo["type"]?.jsonPrimitive?.content == "symbol") m["maxzoom"] = JsonPrimitive(8.5) }
                else m["minzoom"] = JsonPrimitive(maxOf(6.0, lo["minzoom"]?.jsonPrimitive?.content?.toDoubleOrNull() ?: 0.0))
                out.add(JsonObject(m))
            }
        }
        // Flood overlays (drawn over the basemap, under nothing).
        sources["fema11"] = femaRaster(11, 2048); sources["fema12"] = femaRaster(12, 1024); sources["fema13"] = femaRaster(13, 512); sources["fema14"] = femaRaster(14, 512)
        for (s in listOf("zones", "natalerts", "natgauges", "gauges", "shelters", "route", "risky", "blocked", "pin")) { val (k, v) = geo(s); sources[k] = v }
        out.add(layer("zones-fill", "fill", "zones", minzoom = 9.0, paint = buildJsonObject { put("fill-color", riskColor); put("fill-opacity", 0.38) }))
        out.add(layer("zones-line", "line", "zones", minzoom = 11.0, paint = buildJsonObject { put("line-color", riskColor); put("line-width", 0.6); put("line-opacity", 0.8) }))
        for ((z, max) in listOf(11 to 12.0, 12 to 13.0, 13 to 14.0, 14 to 24.0)) {
            out.add(buildJsonObject { put("id", "fema$z"); put("type", "raster"); put("source", "fema$z"); put("minzoom", z.toDouble()); put("maxzoom", max)
                putJsonObject("paint") { put("raster-opacity", 0.75) }; putJsonObject("layout") { put("visibility", "none") } })
        }
        out.add(layer("natalerts-fill", "fill", "natalerts", paint = buildJsonObject { put("fill-color", sigColor); put("fill-opacity", 0.18) }))
        out.add(layer("natalerts-line", "line", "natalerts", paint = buildJsonObject { put("line-color", sigColor); put("line-width", 1.5) }))
        out.add(layer("natgauges", "circle", "natgauges", maxzoom = 9.0, paint = buildJsonObject { put("circle-color", catColor); put("circle-radius", 4.5); put("circle-stroke-color", "#000000"); put("circle-stroke-width", 1) }))
        out.add(layer("route-casing", "line", "route", paint = buildJsonObject { put("line-color", "#003344"); put("line-width", 10) }, layout = buildJsonObject { put("line-cap", "round"); put("line-join", "round") }))
        out.add(layer("route-line", "line", "route", paint = buildJsonObject { put("line-color", "#33F2FF"); put("line-width", 6) }, layout = buildJsonObject { put("line-cap", "round"); put("line-join", "round") }))
        out.add(layer("risky-line", "line", "risky", paint = buildJsonObject { put("line-color", "#FF7319"); put("line-width", 7) }, layout = buildJsonObject { put("line-cap", "round") }))
        out.add(layer("blocked-line", "line", "blocked", paint = buildJsonObject { put("line-color", "#FF2020"); put("line-width", 7) }, layout = buildJsonObject { put("line-cap", "round") }))
        out.add(layer("gauges", "circle", "gauges", minzoom = 7.0, paint = buildJsonObject { put("circle-color", catColor); put("circle-radius", 7); put("circle-stroke-color", "#FFFFFF"); put("circle-stroke-width", 1.5) }))
        out.add(layer("shelters", "circle", "shelters", minzoom = 9.0, paint = buildJsonObject {
            put("circle-color", arr("case", arr("get", "open"), "#1ABF59", "#737373")); put("circle-radius", 7); put("circle-stroke-color", "#FFFFFF"); put("circle-stroke-width", 1.5) }))
        out.add(layer("shelters-label", "symbol", "shelters", minzoom = 13.0, layout = buildJsonObject {
            put("text-field", arr("get", "name")); put("text-font", arr("NotoSans-Regular")); put("text-size", 11); put("text-offset", arr(0, 1.3)); put("text-anchor", "top") },
            paint = buildJsonObject { put("text-color", "#FFFFFF"); put("text-halo-color", "#000000"); put("text-halo-width", 1.2) }))
        out.add(layer("pin", "circle", "pin", paint = buildJsonObject { put("circle-color", "#FFFFFF"); put("circle-radius", 9); put("circle-stroke-color", "#FF3B30"); put("circle-stroke-width", 4) }))
        val style = buildJsonObject {
            put("version", 8); put("name", "Flood Map OSM dark")
            put("glyphs", "asset://basemap/fonts/{fontstack}/{range}.pbf")
            put("sprite", "asset://basemap/sprites/dark")
            put("sources", JsonObject(sources)); put("layers", JsonArray(out))
        }
        flog.notice("[Flood] basemap style built: archives=[${arch.joinToString(",") { it.first }}] layers=${out.size} in ${When.ms(t0)} ms")
        return style.toString()
    }

    // GeoJSON builders for the overlays

    fun line(pts: List<Pt>): String = pts.joinToString(",", "[", "]") { "[${it.x},${it.y}]" }

    fun multiLine(segs: List<List<Pt>>): String =
        "{\"type\":\"FeatureCollection\",\"features\":[" + segs.joinToString(",") { "{\"type\":\"Feature\",\"properties\":{},\"geometry\":{\"type\":\"LineString\",\"coordinates\":${line(it)}}}" } + "]}"

    fun point(p: Pt?): String = if (p == null) "{\"type\":\"FeatureCollection\",\"features\":[]}"
    else "{\"type\":\"FeatureCollection\",\"features\":[{\"type\":\"Feature\",\"properties\":{},\"geometry\":{\"type\":\"Point\",\"coordinates\":[${p.x},${p.y}]}}]}"

    fun esc(s: String) = s.replace("\\", "\\\\").replace("\"", "\\\"")

    fun gauges(gs: Collection<Gauge>): String = "{\"type\":\"FeatureCollection\",\"features\":[" + gs.joinToString(",") {
        "{\"type\":\"Feature\",\"properties\":{\"id\":\"${esc(it.lid)}\",\"c\":\"${it.worst.raw}\"},\"geometry\":{\"type\":\"Point\",\"coordinates\":[${it.lon},${it.lat}]}}"
    } + "]}"

    fun natGauges(gs: List<NatGauge>): String = "{\"type\":\"FeatureCollection\",\"features\":[" + gs.joinToString(",") {
        "{\"type\":\"Feature\",\"properties\":{\"id\":\"${esc(it.lid)}\",\"c\":\"${it.category.raw}\"},\"geometry\":{\"type\":\"Point\",\"coordinates\":[${it.lon},${it.lat}]}}"
    } + "]}"

    fun shelters(ss: List<Shelter>): String = "{\"type\":\"FeatureCollection\",\"features\":[" + ss.joinToString(",") {
        "{\"type\":\"Feature\",\"properties\":{\"id\":${it.id},\"open\":${it.open},\"name\":\"${esc(it.title)}\"},\"geometry\":{\"type\":\"Point\",\"coordinates\":[${it.lon},${it.lat}]}}"
    } + "]}"

    fun natAlerts(a: List<NatAlert>): String = "{\"type\":\"FeatureCollection\",\"features\":[" + a.flatMap { al ->
        al.rings.map { r -> "{\"type\":\"Feature\",\"properties\":{\"sig\":\"${esc(al.sig)}\"},\"geometry\":{\"type\":\"Polygon\",\"coordinates\":[${r.joinToString(",", "[", "]") { c -> "[${c[0]},${c[1]}]" }}]}}" }
    }.joinToString(",") + "]}"
}
