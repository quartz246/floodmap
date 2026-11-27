package com.viabox.floodmap

import android.content.Context
import androidx.compose.runtime.mutableStateListOf
import com.google.firebase.FirebaseApp
import com.google.firebase.Timestamp
import com.google.firebase.appcheck.FirebaseAppCheck
import com.google.firebase.appcheck.debug.DebugAppCheckProviderFactory
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.ListenerRegistration
import com.google.firebase.firestore.SetOptions
import com.google.firebase.firestore.firestoreSettings
import com.google.firebase.firestore.persistentCacheSettings
import com.google.firebase.remoteconfig.FirebaseRemoteConfig
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import java.util.UUID

/** Firebase wiring. Without google-services.json the app runs device-only, which is exactly the disaster case:
 *  no network, no cloud, everything still works. */
object Cloud {
    @Volatile var enabled = false; private set
    @Volatile var modelName = "gemini-3.5-flash-lite"   // Remote Config "model_cloud" can change it

    fun configure(ctx: Context) {
        if (!BuildConfig.HAS_FIREBASE || FirebaseApp.initializeApp(ctx) == null) {
            flog.notice("[Flood] cloud off: no google-services.json (device-only build)")
            return
        }
        // Firebase AI Logic requires App Check. The debug provider is used for the hackathon build: its debug
        // token is printed in logcat (tag DebugAppCheckProvider) and must be added in the Firebase console.
        FirebaseAppCheck.getInstance().installAppCheckProviderFactory(DebugAppCheckProviderFactory.getInstance())
        // Offline persistence: saved places stay readable with no network.
        FirebaseFirestore.getInstance().firestoreSettings = firestoreSettings {
            setLocalCacheSettings(persistentCacheSettings { setSizeBytes(100L * 1024 * 1024) })
        }
        enabled = true
        flog.notice("[Flood] cloud configured project=${FirebaseApp.getInstance().options.projectId} model=$modelName")
        val t0 = System.currentTimeMillis()
        FirebaseAuth.getInstance().signInAnonymously()
            .addOnSuccessListener { flog.notice("[Flood] anon auth ok in ${When.ms(t0)} ms"); CloudStore.listenPlaces() }
            .addOnFailureListener { flog.error("[Flood] anon auth failed: ${it.message}") }
        val t1 = System.currentTimeMillis()
        FirebaseAppCheck.getInstance().getAppCheckToken(false)
            .addOnSuccessListener { flog.notice("[Flood] app check token ok in ${When.ms(t1)} ms, expires ${java.time.Instant.ofEpochMilli(it.expireTimeMillis)}") }
            .addOnFailureListener { flog.error("[Flood] app check token failed: ${it.message} (register the debug token from logcat in the Firebase console)") }
    }
}

// MARK: - Remote Config

object RemoteSettings {
    val defaults: Map<String, Any> = mapOf(
        "model_cloud" to "gemini-3.5-flash-lite",
        "depth_bands" to """[["ankle",0.4],["knee",1.6],["waist",3.3],["chest",4.2],["shoulder",4.7],["neck",5.0],["head",5.75]]""",
        "pack_list" to "",
        "routing_penalties" to """{"sfha":6,"floodway":20,"below_water":50,"warning_sfha_blocked":1,"gauge_radius_m":2000}""",
        "pack_refresh_days" to 7L,
    )
    @Volatile var routing: Map<String, Double> = mapOf("sfha" to 6.0, "floodway" to 20.0, "below_water" to 50.0, "warning_sfha_blocked" to 1.0, "gauge_radius_m" to 2000.0)
    @Volatile var packRefreshDays = 7.0

    fun start() {
        if (!Cloud.enabled) return
        val rc = FirebaseRemoteConfig.getInstance()
        rc.setDefaultsAsync(defaults)
        apply(rc, "defaults")
        val t0 = System.currentTimeMillis()
        rc.fetchAndActivate()
            .addOnSuccessListener { fetched -> flog.notice("[Flood] remote config ${if (fetched) "fetched" else "cached"} in ${When.ms(t0)} ms"); apply(rc, "remote") }
            .addOnFailureListener { flog.error("[Flood] remote config failed: ${it.message}") }
    }

    private fun apply(rc: FirebaseRemoteConfig, from: String) {
        rc.getString("model_cloud").takeIf { it.isNotEmpty() }?.let { Cloud.modelName = it }
        try {
            val a = JSON.parseToJsonElement(rc.getString("depth_bands")).jsonArray
            val marks = a.mapNotNull { x -> val arr = x as? JsonArray ?: return@mapNotNull null
                if (arr.size == 2) { val f = arr[1].jsonPrimitive.doubleOrNull; if (f != null) arr[0].jsonPrimitive.content to f else null } else null }
            if (marks.size >= 3) Depth.marks = marks
        } catch (_: Exception) {}
        rc.getString("pack_list").takeIf { it.isNotEmpty() }?.let { s ->
            try { val l = JSON.decodeFromString(ListSerializer(CountyInfo.serializer()), s); if (l.isNotEmpty()) Counties.list = l } catch (_: Exception) {}
        }
        try {
            val o = JSON.parseToJsonElement(rc.getString("routing_penalties")) as JsonObject
            val m = routing.toMutableMap()
            for ((k, v) in o) v.jsonPrimitive.doubleOrNull?.let { m[k] = it }
            routing = m
        } catch (_: Exception) {}
        packRefreshDays = rc.getDouble("pack_refresh_days").takeIf { it > 0 } ?: 7.0
        flog.notice("[Flood] settings from $from: model=${Cloud.modelName} bands=${Depth.marks.size} counties=${Counties.list.size} routing=${routing.entries.map { "${it.key}=${it.value}" }.sorted().joinToString(",")}")
    }
}

// MARK: - Saved places (users/{uid}/places in Firestore, kept on the phone too)

@Serializable
data class SavedPlace(val id: String, val name: String, val lat: Double, val lon: Double, val fips: String? = null, val created: Long = 0,
                      /** 1 m lidar ground pinned for this place (EPQS), so its answer never changes between online and offline. */
                      val ground1m: Double? = null, val groundAt: Long? = null) {
    val point: Pt get() = Pt(lon, lat)
}

object CloudStore {
    val places = mutableStateListOf<SavedPlace>()
    private var listener: ListenerRegistration? = null
    private val prefs get() = Store.ctx.getSharedPreferences("floodmap", Context.MODE_PRIVATE)

    fun init() {
        prefs.getString("places.v1", null)?.let { s ->
            try { places.addAll(JSON.decodeFromString(ListSerializer(SavedPlace.serializer()), s)) } catch (_: Exception) {}
        }
    }

    private val uid: String? get() = if (Cloud.enabled) FirebaseAuth.getInstance().currentUser?.uid else null

    fun save(name: String, p: Pt) {
        val fips = Counties.at(p)?.fips
        var place = SavedPlace(UUID.randomUUID().toString(), name, p.y, p.x, fips, System.currentTimeMillis())
        val g = Store.liveGround[Live.groundKey(p)]
        val s = Store.spot
        if (g != null && g.live) place = place.copy(ground1m = g.ft, groundAt = g.fetched?.toEpochMilli() ?: System.currentTimeMillis())
        else if (s is Spot.PresetSpot && s.p.ground_1m != null && Geo.dist(p, Pt(s.p.lon, s.p.lat)) < 5) place = place.copy(ground1m = s.p.ground_1m, groundAt = When.parse(s.p.ground_at)?.toEpochMilli())
        places.add(place)
        persist()
        flog.notice("[Flood] place saved $name county=${fips ?: "none"}")
        uid?.let { u ->
            FirebaseFirestore.getInstance().document("users/$u/places/${place.id}").set(mapOf(
                "name" to name, "lat" to p.y, "lon" to p.x, "fips" to (fips ?: ""), "ground_1m" to place.ground1m, "created_at" to FieldValue.serverTimestamp()))
                .addOnFailureListener { flog.error("[Flood] place write failed: ${it.message}") }
        }
        PackManager.refresh("place saved")
        if (place.ground1m == null && Store.online) Live.fetchGround(Store, p)
    }

    /** Pin a 1 m lidar ground value on a saved place that had none (first online lookup). */
    fun pinGround(p: Pt, ft: Double) {
        val i = places.indexOfFirst { Geo.dist(it.point, p) < 5 && it.ground1m == null }
        if (i < 0) return
        places[i] = places[i].copy(ground1m = ft, groundAt = System.currentTimeMillis())
        persist()
        uid?.let { FirebaseFirestore.getInstance().document("users/$it/places/${places[i].id}").set(mapOf("ground_1m" to ft), SetOptions.merge()) }
        flog.notice("[Flood] place ${places[i].name} ground pinned ${fmt(ft, 1)} ft (1 m lidar)")
    }

    fun place(p: Pt): SavedPlace? = places.firstOrNull { Geo.dist(it.point, p) < 5 }

    fun remove(sp: SavedPlace) {
        places.removeAll { it.id == sp.id }
        persist()
        uid?.let { FirebaseFirestore.getInstance().document("users/$it/places/${sp.id}").delete() }
    }

    fun listenPlaces() {
        val u = uid ?: return
        if (listener != null) return
        listener = FirebaseFirestore.getInstance().collection("users/$u/places").addSnapshotListener { snap, err ->
            if (err != null) { flog.error("[Flood] places listen failed: ${err.message}"); return@addSnapshotListener }
            val docs = snap?.documents ?: return@addSnapshotListener
            val remote = docs.mapNotNull { d ->
                val n = d.getString("name") ?: return@mapNotNull null
                val lat = d.getDouble("lat") ?: return@mapNotNull null
                val lon = d.getDouble("lon") ?: return@mapNotNull null
                SavedPlace(d.id, n, lat, lon, d.getString("fips")?.ifEmpty { null }, (d.get("created_at") as? Timestamp)?.toDate()?.time ?: System.currentTimeMillis(), d.getDouble("ground_1m"))
            }
            App.scope.launch {
                val byId = LinkedHashMap<String, SavedPlace>()
                places.forEach { byId[it.id] = it }
                remote.forEach { r -> byId[r.id] = r.copy(groundAt = byId[r.id]?.groundAt) }
                places.clear(); places.addAll(byId.values.sortedBy { it.created })
                persist()
                flog.notice("[Flood] places synced n=${places.size} (from ${if (snap.metadata.isFromCache) "phone cache" else "server"})")
            }
        }
    }

    private fun persist() { prefs.edit().putString("places.v1", JSON.encodeToString(ListSerializer(SavedPlace.serializer()), places.toList())).apply() }
}
