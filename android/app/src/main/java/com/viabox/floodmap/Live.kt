package com.viabox.floodmap

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

/** A feed value plus where it came from: the bundled pack snapshot, the on-phone cache, or a live fetch. */
data class Fed<T>(val value: T, val fetched: Instant?, val origin: Origin) {
    enum class Origin(val label: String) { pack("pack snapshot"), cache("saved on phone"), live("live") }
}

/** NWPS /stageflow response (only the fields the app uses). */
@Serializable private data class SFP(val validTime: String = "", val primary: Double? = null)
@Serializable private data class SFS(val issuedTime: String? = null, val data: List<SFP>? = null)
@Serializable private data class SF(val observed: SFS? = null, val forecast: SFS? = null)

/** Live NOAA / FEMA / USGS feeds, fetched directly (no server on the free plan). Every refresh is saved on the phone
 *  with its fetch time, so when the network drops the app shows the newest copy it has ("as of 2:14 AM, offline").
 *  The bundled pack snapshot is the floor: the app is never empty. */
object Live {
    const val ua = "floodmap-demo/1.0"
    @Volatile var pointCodes: List<String>? = null
    private var refreshing = false
    private val groundInFlight = HashSet<String>()
    var lastRefresh by mutableStateOf<Instant?>(null)
    var lastResult by mutableStateOf("")

    fun groundKey(p: Pt) = "${fmt(p.y, 4)},${fmt(p.x, 4)}"

    // MARK: cache on the phone

    private val dir: File get() = File(Pack.ctx.filesDir, "live").apply { mkdirs() }

    private fun <T> save(name: String, ser: kotlinx.serialization.KSerializer<T>, v: T, at: Instant) {
        try {
            val o = JsonObject(mapOf("fetched" to JsonPrimitive(at.toEpochMilli()), "value" to JSON.encodeToJsonElement(ser, v)))
            val f = File(dir, "$name.json"); val tmp = File(dir, "$name.json.tmp")
            tmp.writeText(o.toString()); tmp.renameTo(f)
        } catch (e: Exception) { flog.error("[Flood] cache write $name failed: $e") }
    }

    private fun <T> load(name: String, ser: kotlinx.serialization.KSerializer<T>): Pair<T, Instant>? = try {
        val o = JSON.parseToJsonElement(File(dir, "$name.json").readText()).jsonObject
        JSON.decodeFromJsonElement(ser, o["value"]!!) to Instant.ofEpochMilli(o["fetched"]!!.jsonPrimitive.longOrNull!!)
    } catch (e: Exception) { null }

    /** At launch: use the phone's saved copy when it is newer than the bundled snapshot. */
    fun loadCache(s: Store) {
        fun <T> pick(name: String, ser: kotlinx.serialization.KSerializer<T>, cur: Fed<T>?): Fed<T>? {
            val (v, at) = load(name, ser) ?: return cur
            val cf = cur?.fetched
            if (cf != null && cf >= at) return cur
            flog.notice("[Flood] cache $name from phone, fetched ${When.short(at)} (${When.age(at)})")
            return Fed(v, at, Fed.Origin.cache)
        }
        s.alerts = pick("alerts", AlertFile.serializer(), s.alerts)
        s.gauges = pick("gauges", GaugeFile.serializer(), s.gauges)
        s.tides = pick("tides", TideFile.serializer(), s.tides)
        s.shelters = pick("shelters", ShelterFile.serializer(), s.shelters)
        s.national = pick("national", NationalFile.serializer(), s.national)
        load("ground", MapSerializer(String.serializer(), Double.serializer()))?.let { (m, _) ->
            for ((k, v) in m) s.liveGround[k] = GroundElev(v, "USGS 1 m lidar (EPQS, saved on this phone)", true, null, "point value from the 1 m 3DEP model")
        }
        load("pointcodes", ListSerializer(String.serializer()))?.let { pointCodes = it.first }
    }

    // MARK: refresh

    fun refreshAll(s: Store, reason: String) {
        if (refreshing) return
        refreshing = true
        val t0 = System.currentTimeMillis()
        flog.notice("[Flood] live refresh start ($reason)")
        App.scope.launch {
            val (alerts, gauges, tides, shelters, national) = coroutineScope {
                val a = async { fetchAlerts() }
                val g = async { fetchGauges(s.gauges?.value) }
                val t = async { fetchTides(s.tides?.value) }
                val sh = async { fetchOpenShelters(s.shelters?.value, s.regions) }
                val na = async { fetchNational() }
                Five(a.await(), g.await(), t.await(), sh.await(), na.await())
            }
            val now = Instant.now()
            val ok = ArrayList<String>(); val bad = ArrayList<String>()
            withContext(Dispatchers.Main) {
                if (alerts != null) { s.alerts = Fed(alerts, now, Fed.Origin.live); ok.add("alerts ${alerts.alerts.size}") } else bad.add("alerts")
                if (gauges != null) { s.gauges = Fed(gauges.first, now, Fed.Origin.live); ok.add("gauges ${gauges.second}/${gauges.first.gauges.size}") } else bad.add("gauges")
                if (tides != null) { s.tides = Fed(tides.first, now, Fed.Origin.live); ok.add("tides ${tides.second}/${tides.first.stations.size}") } else bad.add("tides")
                if (national != null) { s.national = Fed(national, now, Fed.Origin.live); ok.add("US alerts ${national.alerts.size} gauges ${national.gauges.size}") } else bad.add("national")
                if (shelters != null) { s.shelters = Fed(shelters, now, Fed.Origin.live); ok.add("shelters open ${shelters.open_now}") } else bad.add("shelters")
            }
            alerts?.let { save("alerts", AlertFile.serializer(), it, now) }
            gauges?.let { save("gauges", GaugeFile.serializer(), it.first, now) }
            tides?.let { save("tides", TideFile.serializer(), it.first, now) }
            national?.let { save("national", NationalFile.serializer(), it, now) }
            shelters?.let { save("shelters", ShelterFile.serializer(), it, now) }
            val p = s.point
            if (p != null && s.spot is Spot.Gps) fetchPointCodes(p)
            withContext(Dispatchers.Main) {
                lastRefresh = now
                lastResult = if (bad.isEmpty()) "All feeds updated" else "Updated: ${ok.joinToString(", ")}. Failed: ${bad.joinToString(", ")}"
                flog.notice("[Flood] live refresh done in ${When.ms(t0)} ms ok=[${ok.joinToString("; ")}] failed=[${bad.joinToString(",")}]")
                refreshing = false
                s.refreshReport("live refresh", force = true)
            }
        }
    }

    private data class Five<A, B, C, D, E>(val a: A, val b: B, val c: C, val d: D, val e: E)

    // MARK: HTTP

    fun enc(s: String): String = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

    suspend fun get(url: String, q: Map<String, String> = emptyMap(), timeoutMs: Int = 12_000, accept: String = "application/geo+json, application/json"): ByteArray? = withContext(Dispatchers.IO) {
        val full = if (q.isEmpty()) url else url + "?" + q.toSortedMap().entries.joinToString("&") { "${enc(it.key)}=${enc(it.value)}" }
        val u = try { URL(full) } catch (e: Exception) { return@withContext null }
        try {
            val c = u.openConnection() as HttpURLConnection
            c.connectTimeout = timeoutMs; c.readTimeout = timeoutMs
            c.setRequestProperty("User-Agent", ua)
            c.setRequestProperty("Accept", accept)
            val code = c.responseCode
            if (code != 200) { flog.error("[Flood] http $code ${u.host}${u.path}"); c.disconnect(); return@withContext null }
            c.inputStream.use { it.readBytes() }
        } catch (e: Exception) {
            flog.error("[Flood] fetch failed ${u.host}${u.path}: ${e.javaClass.simpleName} ${e.message}")
            null
        }
    }

    fun json(d: ByteArray?): JsonObject? = d?.let { try { JSON.parseToJsonElement(it.toString(Charsets.UTF_8)) as? JsonObject } catch (e: Exception) { null } }

    private fun JsonObject.s(k: String): String? = (get(k) as? JsonPrimitive)?.contentOrNull
    private fun JsonElement?.d(): Double? = (this as? JsonPrimitive)?.let { it.doubleOrNull ?: it.contentOrNull?.toDoubleOrNull() }

    // MARK: NWS alerts

    suspend fun fetchAlerts(): AlertFile? {
        val t0 = System.currentTimeMillis()
        val out = ArrayList<NWSAlert>(); val seen = HashSet<String>()
        for (area in listOf("NJ", "PA")) {
            val j = json(get("https://api.weather.gov/alerts/active", mapOf("area" to area))) ?: return null
            val fs = j.arr("features") ?: return null
            for (f in fs) {
                val p = (f as? JsonObject)?.get("properties") as? JsonObject ?: continue
                val id = p.s("id") ?: continue
                if (!seen.add(id)) continue
                val ugc = ((p["geocode"] as? JsonObject)?.get("UGC") as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull } ?: emptyList()
                out.add(NWSAlert(id, p.s("event") ?: "", p.s("severity"), p.s("urgency"), p.s("headline") ?: "", p.s("areaDesc") ?: "", ugc,
                    p.s("sent"), p.s("effective"), p.s("onset"), p.s("expires"), p.s("ends"), p.s("senderName") ?: "",
                    (p.s("description") ?: "").take(2500), (p.s("instruction") ?: "").take(1200)))
            }
        }
        flog.notice("[Flood] alerts live: ${out.size} active NJ+PA, ${out.count { it.isFlood }} flood-related, in ${When.ms(t0)} ms")
        return AlertFile(When.iso(), "NWS api.weather.gov/alerts/active (live)", out)
    }

    suspend fun fetchPointCodes(p: Pt) {
        val j = json(get("https://api.weather.gov/points/${fmt(p.y, 4)},${fmt(p.x, 4)}")) ?: return
        val pr = j["properties"] as? JsonObject ?: return
        val codes = listOf("forecastZone", "county", "fireWeatherZone").mapNotNull { pr.s(it)?.split("/")?.last() }
        pointCodes = codes
        save("pointcodes", ListSerializer(String.serializer()), codes, Instant.now())
        flog.notice("[Flood] nws point codes ${codes.joinToString(",")}")
    }

    // MARK: NWPS gauges (observed + forecast; flood stages and impacts come from the pack)

    suspend fun fetchGauges(base: GaugeFile?): Pair<GaugeFile, Int>? {
        val file = base ?: return null
        val t0 = System.currentTimeMillis()
        val lids = file.gauges.keys.toList()
        val results = coroutineScope {
            lids.map { lid -> async { lid to get("https://api.water.noaa.gov/nwps/v1/gauges/$lid/stageflow")?.let { try { JSON.decodeFromString<SF>(it.toString(Charsets.UTF_8)) } catch (e: Exception) { null } } } }.awaitAll()
        }
        val gauges = file.gauges.toMutableMap()
        var n = 0
        for ((lid, sf) in results) {
            if (sf == null) continue
            val g = gauges[lid] ?: continue
            val obs = (sf.observed?.data ?: emptyList()).mapNotNull { p -> p.primary?.let { if (it > -999) TV(p.validTime, it) else null } }
            val fc = (sf.forecast?.data ?: emptyList()).mapNotNull { p -> p.primary?.let { if (it > -999) TV(p.validTime, it) else null } }
            val thin = obs.takeLast(192).filterIndexed { i, _ -> i % 4 == 0 } + listOfNotNull(obs.lastOrNull())
            gauges[lid] = g.copy(observed = Series(sf.observed?.issuedTime, thin), forecast = Series(sf.forecast?.issuedTime, fc))
            n++
        }
        if (n == 0) return null
        val out = file.copy(fetched = When.iso(), source = "NOAA NWPS api.water.noaa.gov (live)", gauges = gauges)
        val worst = gauges.values.filter { it.worst.rank >= FloodCategory.minor.rank }.joinToString(" ") { "${it.lid}=${it.worst.raw}" }
        flog.notice("[Flood] gauges live: $n/${lids.size} updated in ${When.ms(t0)} ms; at/forecast minor+: $worst")
        return out to n
    }

    // MARK: CO-OPS tides (NAVD88)

    suspend fun fetchTides(base: TideFile?): Pair<TideFile, Int>? {
        val file = base ?: return null
        val t0 = System.currentTimeMillis()
        val f = DateTimeFormatter.ofPattern("yyyyMMdd HH:mm").withZone(ZoneOffset.UTC)
        val now = Instant.now()
        val beg = f.format(now.minusSeconds(36 * 3600)); val end = f.format(now.plusSeconds(48 * 3600)); val nowS = f.format(now)
        var n = 0
        val stations = file.stations.toMutableList()
        for (i in stations.indices) {
            val sid = stations[i].id
            val q = mapOf("station" to sid, "datum" to "NAVD", "units" to "english", "time_zone" to "gmt", "format" to "json", "application" to "floodmap-demo")
            val api = "https://api.tidesandcurrents.noaa.gov/api/prod/datagetter"
            val wl = json(get(api, q + mapOf("product" to "water_level", "begin_date" to beg, "end_date" to nowS)))?.arr("data")
            if (wl != null) {
                val obs = wl.mapNotNull { d -> val o = d as? JsonObject ?: return@mapNotNull null; val t = o.s("t"); val v = o.s("v")?.toDoubleOrNull(); if (t != null && v != null) TV(t, v) else null }
                if (obs.isNotEmpty()) { stations[i] = stations[i].copy(observed = obs.filterIndexed { k, _ -> k % 10 == 0 } + obs.last()); n++ }
            }
            val pr = json(get(api, q + mapOf("product" to "predictions", "interval" to "hilo", "begin_date" to beg, "end_date" to end)))?.arr("predictions")
            if (pr != null) stations[i] = stations[i].copy(hilo = pr.mapNotNull { d -> val o = d as? JsonObject ?: return@mapNotNull null; val t = o.s("t"); val v = o.s("v")?.toDoubleOrNull(); if (t != null && v != null) HiLo(t, v, o.s("type") ?: "") else null })
        }
        if (n == 0) return null
        flog.notice("[Flood] tides live: $n/${stations.size} stations in ${When.ms(t0)} ms")
        return file.copy(fetched = When.iso(), source = "NOAA CO-OPS api.tidesandcurrents.noaa.gov (live)", stations = stations) to n
    }

    // MARK: FEMA open shelters

    suspend fun fetchOpenShelters(base: ShelterFile?, regions: List<Region>): ShelterFile? {
        val file = base ?: return null
        if (regions.isEmpty()) return null
        val t0 = System.currentTimeMillis()
        val w = regions.minOf { it.bbox[0] } - 0.15; val s = regions.minOf { it.bbox[1] } - 0.15
        val e = regions.maxOf { it.bbox[2] } + 0.15; val n = regions.maxOf { it.bbox[3] } + 0.15
        val j = json(get("https://gis.fema.gov/arcgis/rest/services/NSS/FEMA_NSS/MapServer/0/query", mapOf(
            "where" to "1=1", "geometry" to "$w,$s,$e,$n", "geometryType" to "esriGeometryEnvelope", "inSR" to "4326", "outSR" to "4326",
            "outFields" to "*", "returnGeometry" to "true", "f" to "json"))) ?: return null
        val fs = j.arr("features") ?: return null
        val openIds = HashSet<Long>()
        val list = file.shelters.toMutableList()
        for (f in fs) {
            val fo = f as? JsonObject ?: continue
            val raw = fo["attributes"] as? JsonObject ?: continue
            val a = raw.mapKeys { it.key.lowercase() }
            val id = (a["shelter_id"] as? JsonPrimitive)?.longOrNull ?: continue
            openIds.add(id)
            if (list.none { it.id == id }) {
                val g = fo["geometry"] as? JsonObject
                val lon = g?.get("x").d() ?: a["longitude"].d() ?: continue
                val lat = g?.get("y").d() ?: a["latitude"].d() ?: continue
                fun st(k: String) = (a[k] as? JsonPrimitive)?.contentOrNull
                list.add(Shelter(id, st("shelter_name") ?: "Shelter", st("address") ?: st("address_1") ?: "", st("city") ?: "", st("state"), st("zip"),
                    lat, lon, true, st("shelter_status") ?: "OPEN", a["evacuation_capacity"].d(), st("ada_compliant"), st("wheelchair_accessible"),
                    st("pet_accommodations_code"), null, null, null, null, st("org_name") ?: "", ""))
            }
        }
        val updated = list.map { it.copy(open = openIds.contains(it.id)) }
        flog.notice("[Flood] shelters live: ${openIds.size} open in NJ/PA demo areas (${fs.size} features) in ${When.ms(t0)} ms")
        return file.copy(shelters = updated, open_now = openIds.size, fetched = When.iso(), source = "FEMA ESF#6 Shelter System, open shelters layer (live)")
    }

    // MARK: National flood layers (NOAA eventdriven map services)

    suspend fun fetchNational(): NationalFile? {
        val t0 = System.currentTimeMillis()
        val base = "https://mapservices.weather.noaa.gov/eventdriven/rest/services"
        suspend fun features(url: String, q: Map<String, String>): JsonArray? {
            for (attempt in 0 until 2) {
                val f = json(get(url, q, timeoutMs = 20_000))?.arr("features")
                if (f != null && (f.isNotEmpty() || attempt == 1)) return f
                delay(2000)   // the service sometimes answers empty mid-update
            }
            return null
        }
        val (wf, gf) = coroutineScope {
            val w = async { features("$base/WWA/watch_warn_adv/MapServer/1/query", mapOf(
                "where" to "phenom in ('FL','FA','FF','CF','LS') and sig in ('W','A','Y')", "outFields" to "prod_type,phenom,sig,wfo,ends,expiration,issuance",
                "returnGeometry" to "true", "outSR" to "4326", "maxAllowableOffset" to "0.01", "geometryPrecision" to "3", "f" to "json")) }
            val g = async { features("$base/water/riv_gauges/MapServer/0/query", mapOf(
                "where" to "status in ('action','minor','moderate','major')", "outFields" to "gaugelid,status,location,waterbody,state,obstime,observed,units,flood,moderate,major",
                "returnGeometry" to "true", "outSR" to "4326", "f" to "json")) }
            w.await() to g.await()
        }
        if (wf == null || gf == null) return null
        val alerts = wf.mapNotNull { f ->
            val fo = f as? JsonObject ?: return@mapNotNull null
            val a = fo["attributes"] as? JsonObject ?: return@mapNotNull null
            val rings = ((fo["geometry"] as? JsonObject)?.get("rings") as? JsonArray)?.map { r -> r.jsonArray.map { c -> c.jsonArray.map { it.jsonPrimitive.doubleOrNull ?: 0.0 } } } ?: return@mapNotNull null
            NatAlert(a.s("prod_type") ?: "", a.s("sig") ?: "", a.s("wfo"), a.s("ends") ?: a.s("expiration"), a.s("issuance"), rings.filter { it.size >= 4 })
        }
        val gauges = gf.mapNotNull { f ->
            val fo = f as? JsonObject ?: return@mapNotNull null
            val a = fo["attributes"] as? JsonObject ?: return@mapNotNull null
            val geo = fo["geometry"] as? JsonObject ?: return@mapNotNull null
            val x = geo["x"].d() ?: return@mapNotNull null; val y = geo["y"].d() ?: return@mapNotNull null
            NatGauge(a.s("gaugelid") ?: "", a.s("status") ?: "", "${a.s("waterbody") ?: ""} at ${a.s("location") ?: ""}", a.s("state"), a.s("obstime"),
                a["observed"].d(), a.s("units"), a["flood"].d(), a["moderate"].d(), a["major"].d(), y, x)
        }
        flog.notice("[Flood] national live: ${alerts.size} flood alert polygons, ${gauges.size} gauges at action+ in ${When.ms(t0)} ms")
        return NationalFile(When.iso(), "NOAA NWS eventdriven map services (live)", alerts, gauges)
    }

    // MARK: USGS EPQS ground elevation (1 m lidar point query), cached per spot

    fun fetchGround(s: Store, p: Pt) {
        val key = groundKey(p)
        synchronized(groundInFlight) { if (!groundInFlight.add(key)) return }
        App.scope.launch {
            val t0 = System.currentTimeMillis()
            val d = json(get("https://epqs.nationalmap.gov/v1/json", mapOf("x" to fmt(p.x, 6), "y" to fmt(p.y, 6), "units" to "Feet", "wkid" to "4326"), timeoutMs = 15_000))
            synchronized(groundInFlight) { groundInFlight.remove(key) }
            val v = d?.get("value").d()
            if (v == null || v <= -1000) { flog.error("[Flood] epqs no value for $key"); return@launch }
            withContext(Dispatchers.Main) {
                s.liveGround[key] = GroundElev(v, "USGS 1 m lidar (EPQS, looked up online)", true, Instant.now(), "point value from the 1 m 3DEP model")
                CloudStore.pinGround(p, v)
            }
            save("ground", MapSerializer(String.serializer(), Double.serializer()), s.liveGround.filterValues { it.live }.mapValues { it.value.ft }, Instant.now())
            flog.notice("[Flood] epqs ground $key = ${fmt(v, 1)} ft in ${When.ms(t0)} ms")
            withContext(Dispatchers.Main) { s.refreshReport("epqs", force = true) }
        }
    }

    // MARK: US Census geocoder (free, public, policy-compliant; used only for a typed full address when online)

    suspend fun censusGeocode(address: String): SearchItem? {
        val j = json(get("https://geocoding.geo.census.gov/geocoder/locations/onelineaddress",
            mapOf("address" to address, "benchmark" to "Public_AR_Current", "format" to "json"), timeoutMs = 10_000)) ?: return null
        val m = ((j["result"] as? JsonObject)?.get("addressMatches") as? JsonArray)?.firstOrNull() as? JsonObject ?: return null
        val c = m["coordinates"] as? JsonObject ?: return null
        val x = c["x"].d() ?: return null; val y = c["y"].d() ?: return null
        val name = (m["matchedAddress"] as? JsonPrimitive)?.contentOrNull ?: address
        flog.notice("[Flood] census geocoder matched '$name'")
        return SearchItem(name, "address (US Census, online)", Pt(x, y))
    }
}
