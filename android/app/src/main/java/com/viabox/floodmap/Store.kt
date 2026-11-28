package com.viabox.floodmap

import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Instant

/** Where the app thinks the user is: real GPS, or a demo preset (for showing NJ / Philadelphia from anywhere). */
sealed class Spot {
    data object Gps : Spot()
    data class PresetSpot(val p: Preset) : Spot()
    data class Pinned(val p: Pt) : Spot()
}

object Store {
    lateinit var ctx: Context
    var manifest: Manifest? = null; private set
    val presets: List<Preset> get() = manifest?.presets ?: emptyList()
    /** Downloaded county packs first (bigger, newer), then the bundled demo regions. */
    val regions: List<Region> get() = PackManager.regions + (manifest?.regions ?: emptyList())

    var spot by mutableStateOf<Spot>(Spot.Gps); private set
    var gpsCoord by mutableStateOf<Pt?>(null); private set
    var gpsDenied by mutableStateOf(false); private set
    val regionData = mutableStateMapOf<String, RegionData>()
    val loading = mutableStateMapOf<String, Boolean>()
    var report by mutableStateOf<FloodReport?>(null); private set
    var scenario by mutableStateOf(ScenarioKind.base)

    var online by mutableStateOf(false); private set
    var networkKnown by mutableStateOf(false); private set

    var gauges by mutableStateOf<Fed<GaugeFile>?>(null)
    var tides by mutableStateOf<Fed<TideFile>?>(null)
    var alerts by mutableStateOf<Fed<AlertFile>?>(null)
    var shelters by mutableStateOf<Fed<ShelterFile>?>(null)
    var national by mutableStateOf<Fed<NationalFile>?>(null)
    val liveGround = mutableStateMapOf<String, GroundElev>()
    var guidance: Guidance? = null; private set

    private var lastReportPoint: Pt? = null
    private var started = false

    fun init(c: Context) {
        ctx = c
        val t0 = System.currentTimeMillis()
        manifest = Pack.manifest()
        guidance = Pack.decode<Guidance>("guidance.json")
        Pack.decode<GaugeFile>("gauges.json")?.let { gauges = Fed(it, When.parse(it.fetched), Fed.Origin.pack) }
        Pack.decode<TideFile>("tides.json")?.let { tides = Fed(it, When.parse(it.fetched), Fed.Origin.pack) }
        Pack.decode<AlertFile>("alerts.json")?.let { alerts = Fed(it, When.parse(it.fetched), Fed.Origin.pack) }
        Pack.decode<ShelterFile>("shelters.json")?.let { shelters = Fed(it, When.parse(it.fetched), Fed.Origin.pack) }
        Pack.decode<NationalFile>("national.json")?.let { national = Fed(it, When.parse(it.fetched), Fed.Origin.pack) }
        flog.notice("[Flood] pack manifest ${manifest?.files?.size ?: 0} files ${fmt(manifest?.total_mb ?: 0.0, 1)} MB, ${manifest?.regions?.size ?: 0} regions; gauges ${gauges?.value?.gauges?.size ?: 0} tides ${tides?.value?.stations?.size ?: 0} alerts ${alerts?.value?.alerts?.size ?: 0} shelters ${shelters?.value?.shelters?.size ?: 0} in ${When.ms(t0)} ms")
        Live.loadCache(this)
        mergeShelterFlood(Pack.decode<ShelterFile>("shelters.json")?.shelters ?: emptyList(), "bundled")
        restoreSpot()
    }

    // MARK: lifecycle

    fun start() {
        if (started) return
        started = true
        val cm = ctx.getSystemService(ConnectivityManager::class.java)
        fun update(up: Boolean, how: String) {
            App.scope.launch(Dispatchers.Main) {
                val was = online
                online = up; networkKnown = true
                flog.notice("[Flood] network ${if (up) "ONLINE" else "OFFLINE"} via [$how]")
                if (!up) logOfflineAges()
                if (up && !was) { Live.refreshAll(this@Store, "network back"); Mesh.cameOnline() }
            }
        }
        val nets = HashMap<Network, String>()
        cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                val how = when {
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                    else -> "other"
                }
                val up = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                val key = "$up/$how"
                if (nets[network] != key) { nets[network] = key; update(up, how) }
            }
            override fun onLost(network: Network) { nets.remove(network); update(false, "") }
        })
        // Nothing connected at launch: no callback ever fires, so say OFFLINE now.
        if (cm.activeNetwork == null) update(false, "")
        startGPS()
        refreshReport("start")
        RemoteSettings.start()
        CloudStore.listenPlaces()
        PackManager.refresh("launch")
    }

    private val listener = LocationListener { loc: Location ->
        if (!loc.hasAccuracy() || loc.accuracy >= 200) return@LocationListener
        val first = gpsCoord == null
        gpsCoord = Pt(loc.longitude, loc.latitude)
        gpsDenied = false
        if (first) flog.notice("[Flood] gps fix ${fmt(loc.latitude, 4)},${fmt(loc.longitude, 4)} ±${loc.accuracy.toInt()} m")
        if (spot is Spot.Gps) refreshReport("gps")
    }

    val hasLocationPermission: Boolean
        get() = ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
            ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED

    @SuppressLint("MissingPermission")
    fun startGPS() {
        if (!hasLocationPermission) { flog.notice("[Flood] location permission not granted: demo places still work"); return }
        val lm = ctx.getSystemService(LocationManager::class.java)
        for (prov in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)) {
            try { if (lm.isProviderEnabled(prov)) lm.requestLocationUpdates(prov, 5000L, 10f, listener, Looper.getMainLooper()) } catch (e: Exception) { }
        }
        flog.notice("[Flood] location updates started")
    }

    fun locationResult(granted: Boolean) {
        gpsDenied = !granted
        flog.notice("[Flood] location permission ${if (granted) "granted" else "denied: use a demo place"}")
        if (granted) startGPS()
    }

    // MARK: where am I

    val point: Pt? get() = when (val s = spot) { is Spot.Gps -> gpsCoord; is Spot.PresetSpot -> Pt(s.p.lon, s.p.lat); is Spot.Pinned -> s.p }

    val spotLabel: String get() = when (val s = spot) {
        is Spot.Gps -> if (gpsCoord == null) (if (gpsDenied || !hasLocationPermission) "Location off" else "Finding you…") else "My location"
        is Spot.PresetSpot -> s.p.name
        is Spot.Pinned -> "Dropped pin"
    }

    val isSimulated: Boolean get() = spot !is Spot.Gps

    fun region(p: Pt): Region? = regions.firstOrNull { it.contains(p.x, p.y) } ?: regions.firstOrNull { it.contains(p.x, p.y, 0.01) }
    val currentRegion: Region? get() = point?.let { region(it) }

    fun chooseSpot(s: Spot) {
        spot = s
        persistSpot()
        refreshReport("spot")
    }

    fun ensureLoaded(r: Region) {
        if (regionData.containsKey(r.id) || loading.containsKey(r.id)) return
        loading[r.id] = true
        App.scope.launch(Dispatchers.Default) {
            val d = Pack.loadRegion(r)
            withContext(Dispatchers.Main) {
                regionData[r.id] = d
                loading.remove(r.id)
                computeShelterZones(d)
                refreshReport("region loaded", force = true)
            }
        }
    }

    fun refreshReport(reason: String, force: Boolean = false) {
        val p = point ?: run { report = null; return }
        if (!force && reason == "gps" && report != null) lastReportPoint?.let { if (Geo.dist(it, p) < 15) return }
        val reg = region(p)
        if (reg != null && !regionData.containsKey(reg.id)) ensureLoaded(reg)
        val data = reg?.let { regionData[it.id] }
        val key = Live.groundKey(p)
        // Ground: a pinned 1 m lidar value (demo places, saved places) is used online AND offline, unchanged. Other spots:
        // a 1 m lidar lookup (online, then saved on the phone) or the offline grid; when the lidar value replaces the
        // grid it is shown as "updated", never silently.
        val pinned = pinnedGround(p)
        var ground = pinned ?: liveGround[key]
        if (pinned == null && ground != null) {
            val grid = data?.elev?.sample(p.x, p.y)
            if (grid != null && kotlin.math.abs(ground.ft - grid) >= 0.3) ground = ground.copy(updatedFrom = grid)
        }
        report = Flood.report(p, spotLabel, data, gauges?.value, ground)
        lastReportPoint = p
        if (online && pinned == null && !liveGround.containsKey(key)) Live.fetchGround(this, p)
    }

    /** Copy the build-time flood check (zone, ground, BFE, depth) onto the shelters in use. The live/saved shelter list
     *  can predate the check, so pack data always wins for these fields. */
    fun mergeShelterFlood(src: List<Shelter>, source: String) {
        val cur = shelters ?: return
        if (src.isEmpty()) return
        val byId = HashMap<Long, Shelter>()
        for (x in src) if ((x.fld_zone != null || x.ground_1m != null) && !byId.containsKey(x.id)) byId[x.id] = x
        var n = 0
        val list = cur.value.shelters.map { s ->
            val f = byId[s.id] ?: return@map s
            n++
            s.copy(fld_zone = f.fld_zone, zone_sub = f.zone_sub, zone_risk = f.zone_risk, ground_1m = f.ground_1m, bfe = f.bfe, depth100 = f.depth100)
        }
        shelters = cur.copy(value = cur.value.copy(shelters = list))
        flog.notice("[Flood] shelter zone check n=$n in_zone=${list.count { it.inFloodZone }} source=$source")
    }

    /** Shelters still without zone data inside a loaded region: point-in-polygon against its zones, ground from its grid
     *  and BFE by the FEMA rule, so ranking never relies on a missing check. */
    fun computeShelterZones(d: RegionData) {
        val cur = shelters ?: return
        var n = 0
        val list = cur.value.shelters.map { s ->
            if (s.fld_zone != null || !d.region.contains(s.lon, s.lat)) return@map s
            val p = s.pt
            val z = d.zone(p) ?: return@map s
            val g = s.ground_1m ?: d.elev?.sample(p.x, p.y)
            val b = Flood.bfe(p, z, d.bfe)?.ft
            n++
            s.copy(fld_zone = z.zone, zone_sub = z.subtype, zone_risk = z.risk.name, ground_1m = g, bfe = b ?: s.bfe, depth100 = if (b != null && g != null) b - g else s.depth100)
        }
        if (n == 0) return
        shelters = cur.copy(value = cur.value.copy(shelters = list))
        flog.notice("[Flood] shelter zone check n=$n in_zone=${list.count { it.inFloodZone }} source=computed(${d.region.id})")
    }

    /** FEMA zone at any point covered by a loaded region (destinations, shelters without a pack check). */
    fun zoneAt(p: Pt): Zone? {
        for (r in regions) if (r.contains(p.x, p.y)) regionData[r.id]?.zone(p)?.let { return it }
        return null
    }

    fun pinnedGround(p: Pt): GroundElev? {
        val s = spot
        if (s is Spot.PresetSpot && s.p.ground_1m != null) {
            val at = When.parse(s.p.ground_at)
            return GroundElev(s.p.ground_1m, "USGS 1 m lidar (EPQS), pinned ${at?.let { When.short(it) } ?: ""}", false, at, "same value online and offline")
        }
        val sp = CloudStore.place(p)
        if (sp?.ground1m != null) return GroundElev(sp.ground1m, "USGS 1 m lidar (EPQS), pinned for this saved place", false, sp.groundAt?.let { Instant.ofEpochMilli(it) }, "same value online and offline")
        return null
    }

    // MARK: alerts / shelters near me

    /** Alerts whose NWS county or forecast-zone codes cover the spot (presets carry their codes; a GPS spot is matched
     *  through its region's preset codes). */
    val alertsHere: List<NWSAlert> get() {
        val a = alerts?.value?.alerts ?: return emptyList()
        val codes = HashSet<String>()
        (spot as? Spot.PresetSpot)?.p?.let { p -> listOfNotNull(p.zone, p.county).forEach { codes.add(it) } }
        currentRegion?.let { r -> presets.filter { it.region == r.id }.forEach { p -> listOfNotNull(p.zone, p.county).forEach { codes.add(it) } } }
        Live.pointCodes?.forEach { codes.add(it) }
        point?.let { p -> Counties.at(p)?.let { codes.add(it.ugc) } }
        return a.filter { it.active && it.ugc.any { u -> codes.contains(u) } }
    }

    val activeAlerts: List<NWSAlert> get() = (alerts?.value?.alerts ?: emptyList()).filter { it.active }

    fun nearestShelters(n: Int = 5): List<Pair<Shelter, Double>> {
        val p = point ?: return emptyList()
        val s = shelters?.value?.shelters ?: return emptyList()
        // Open shelters first, then distance (same order as the iPhone app).
        return s.map { it to Geo.dist(p, it.pt) }.sortedWith(compareBy<Pair<Shelter, Double>>({ if (it.first.open) 0 else 1 }, { it.second })).take(n)
    }

    // MARK: persistence

    private val prefs get() = ctx.getSharedPreferences("floodmap", Context.MODE_PRIVATE)

    private fun persistSpot() {
        val v = when (val s = spot) { is Spot.Gps -> "gps"; is Spot.PresetSpot -> "preset:${s.p.id}"; is Spot.Pinned -> "pin:${s.p.y},${s.p.x}" }
        prefs.edit().putString("spot", v).apply()
        flog.notice("[Flood] spot = $spotLabel")
    }

    private fun restoreSpot() {
        val s = prefs.getString("spot", null) ?: return
        if (s.startsWith("preset:")) presets.firstOrNull { it.id == s.drop(7) }?.let { spot = Spot.PresetSpot(it) }
        else if (s.startsWith("pin:")) {
            val parts = s.drop(4).split(",").mapNotNull { it.toDoubleOrNull() }
            if (parts.size == 2) spot = Spot.Pinned(Pt(parts[1], parts[0]))
        }
    }

    // MARK: data ages for the OFFLINE banner

    data class Age(val id: String, val what: String, val date: Instant?, val origin: String)
    val ages: List<Age> get() {
        val out = ArrayList<Age>()
        alerts?.let { out.add(Age("alerts", "NWS alerts", it.fetched, it.origin.label)) }
        gauges?.let { out.add(Age("gauges", "River & tide gauges", it.fetched, it.origin.label)) }
        tides?.let { out.add(Age("tides", "Tide stations", it.fetched, it.origin.label)) }
        shelters?.let { out.add(Age("shelters", "Shelters", it.fetched, it.origin.label)) }
        national?.let { out.add(Age("national", "US flood alerts & gauges", it.fetched, it.origin.label)) }
        report?.let { out.add(Age("zones", "FEMA flood zones", it.zonesFetched, "pack")) }
        return out
    }

    fun loadAllRegions() { regions.forEach { ensureLoaded(it) } }

    val gpsPoint: Pt? get() = gpsCoord

    /** Counties (FIPS) under an active NWS flood warning (county UGC codes or the county's name in the alert area). */
    val warningCounties: Set<String> get() {
        val out = HashSet<String>()
        for (a in activeAlerts) {
            if (!(a.isFlood && a.event.contains("warning", ignoreCase = true))) continue
            for (c in Counties.list) if (a.ugc.contains(c.ugc) || a.area.contains(c.name.split(" County").first(), ignoreCase = true)) out.add(c.fips)
        }
        return out
    }

    /** A county pack arrived: add its gauges and shelters, and recompute the spot (it may now be covered). */
    fun packInstalled(m: PackManifest) {
        Pack.decode<GaugeFile>("gauges_${m.rid}.json")?.let { g ->
            gauges?.let { cur ->
                val merged = cur.value.gauges.toMutableMap()
                for ((k, v) in g.gauges) if (!merged.containsKey(k)) merged[k] = v
                gauges = cur.copy(value = cur.value.copy(gauges = merged, regions = cur.value.regions + (m.rid to g.gauges.keys.toList())))
            }
        }
        Pack.decode<ShelterFile>("shelters_${m.rid}.json")?.let { sf ->
            shelters?.let { cur ->
                val have = cur.value.shelters.map { it.id }.toHashSet()
                shelters = cur.copy(value = cur.value.copy(shelters = cur.value.shelters + sf.shelters.filter { !have.contains(it.id) }))
            }
            mergeShelterFlood(sf.shelters, "pack ${m.rid} v${m.version}")
        }
        regionData.remove(m.rid)
        refreshReport("pack installed", force = true)
    }

    fun logOfflineAges() {
        val now = Instant.now()
        val parts = ages.joinToString("; ") { "${it.what}=${it.date?.let { d -> When.age(d, now) } ?: "?"}(${it.origin})" }
        flog.notice("[Flood] offline: working from saved data; data ages $parts")
    }

    /** Oldest live-feed time (alerts, gauges): what the banner leads with. */
    val feedsAsOf: Instant? get() = listOfNotNull(alerts?.fetched, gauges?.fetched).minOrNull()
}
