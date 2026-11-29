package com.viabox.floodmap

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.google.firebase.Firebase
import com.google.firebase.ai.InferenceSource
import com.google.firebase.ai.ai
import com.google.firebase.ai.type.GenerativeBackend
import com.google.firebase.ai.type.Schema
import com.google.firebase.ai.type.content
import com.google.firebase.ai.type.generationConfig
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

// HighGround agents on Android. Port of ios/FloodMap/Mesh.swift: the same messages, the same rules.
//
// Each phone's agent tells the agents on nearby phones what its owner needs, and answers their needs from what its own
// owner reported. Rules built in: opt-in only; personal details are removed on the phone before anything is sent;
// agents exchange knowledge, never a person's location; where to go is a public place; this never replaces 911.
//
// Radio: this app speaks the iPhone app's second link, byte for byte: each device advertises `_hgmesh._tcp` on the
// local network, and devices connect over TCP. Frames are a 4-byte length + payload; the first frame on a connection
// is 0x01 + the sender's mesh id; every other frame is one MeshMsg as JSON. So an Android phone and an iPhone on the
// same Wi-Fi or hotspot (no internet needed) are in one mesh. Bluetooth is the third link (BleLink.kt); the iPhone's AWDL link is not on Android.

@Serializable
data class MeshNeed(val category: String, val item: String, val urgency: String, val summary: String)

@Serializable
data class MeshMsg(
    val id: String,
    val kind: String,              // need | agent | post | hello
    val tag: String? = null,       // post: danger | road | need | offer | info · agent: ask | answer | know | ack
    val from: String,              // anonymous id like "N-4F2A", never a name
    val ttl: Int,
    val hops: Int,
    val at: Double,
    val need: MeshNeed? = null,
    val replyTo: String? = null,
    val to: String? = null,
    val text: String? = null,
    val lat: Double? = null,
    val lon: Double? = null,
    val place: String? = null,
)

// MARK: - The link: TCP with length frames (plain java.net, so the JVM tests run the real thing)

class NetLink(val name: String, private val log: (String) -> Unit = {}) {
    var onPeers: (List<String>) -> Unit = {}
    var onData: (ByteArray, String) -> Unit = { _, _ -> }
    private val server = ServerSocket(0)
    val port: Int get() = server.localPort
    @Volatile private var running = false
    private val t0 = System.currentTimeMillis()

    private class Conn(val s: Socket, @Volatile var name: String?) {
        val out = DataOutputStream(s.getOutputStream().buffered())
    }
    private val conns = CopyOnWriteArrayList<Conn>()
    private val dialing = ConcurrentHashMap<String, Long>()

    val readyNames: List<String> get() = conns.mapNotNull { it.name }.distinct().sorted()

    fun start() {
        running = true
        thread(isDaemon = true, name = "mesh-accept") {
            while (running) {
                try { val s = server.accept(); log("net incoming connection t=${When.ms(t0)} ms"); adopt(s, null) }
                catch (_: Exception) { if (running) Thread.sleep(200) }
            }
        }
        log("net link listening port=$port as $name")
    }

    fun stop() {
        running = false
        try { server.close() } catch (_: Exception) {}
        for (c in conns) try { c.s.close() } catch (_: Exception) {}
        conns.clear(); dialing.clear()
    }

    /** Dial a device found on the network unless there is a connection to it already. Both sides dial; a spare connection is harmless. */
    fun dial(host: InetAddress, port: Int, peer: String) {
        if (!running || peer == name || readyNames.contains(peer)) return
        val now = System.currentTimeMillis()
        dialing[peer]?.let { if (now - it < 4000) return }
        dialing[peer] = now
        thread(isDaemon = true, name = "mesh-dial") {
            try {
                log("net dial to=$peer t=${When.ms(t0)} ms")
                val s = Socket(); s.connect(InetSocketAddress(host, port), 6000)
                adopt(s, peer)
            } catch (e: Exception) { log("net connection failed peer=$peer ${e.javaClass.simpleName} ${e.message}") }
        }
    }

    private fun adopt(s: Socket, peer: String?) {
        s.tcpNoDelay = true
        val c = Conn(s, peer)
        conns.add(c)
        thread(isDaemon = true, name = "mesh-read") {
            try {
                frame(c, byteArrayOf(1) + name.toByteArray())
                log("net connection ready peer=${peer ?: "unnamed yet"} t=${When.ms(t0)} ms")
                if (peer != null) onPeers(readyNames)
                val inp = DataInputStream(s.getInputStream().buffered())
                while (running) {
                    val n = inp.readInt()
                    if (n <= 0 || n >= 1_000_000) break
                    val body = ByteArray(n); inp.readFully(body)
                    if (body[0].toInt() == 1) {
                        c.name = String(body, 1, n - 1)
                        log("net peer named ${c.name} t=${When.ms(t0)} ms")
                        onPeers(readyNames)
                    } else c.name?.let { onData(body, it) }
                }
            } catch (_: Exception) {}
            try { s.close() } catch (_: Exception) {}
            if (conns.remove(c) && running) { log("net connection closed peer=${c.name ?: "?"} t=${When.ms(t0)} ms"); onPeers(readyNames) }
        }
    }

    private fun frame(c: Conn, payload: ByteArray) {
        synchronized(c) { c.out.writeInt(payload.size); c.out.write(payload); c.out.flush() }
    }

    /** Send to every connected device except `except`, on every connection to it. A device that restarted leaves a dead
     *  connection behind that still accepts one write (measured Nov 29 with an iPhone: the question went into the dead
     *  one and was lost), so a spare copy goes on each; the receiver drops a message id it has already seen. */
    fun send(data: ByteArray, except: String? = null) {
        for (c in conns) {
            val n = c.name ?: continue
            if (n == except) continue
            try { frame(c, data) } catch (_: Exception) { try { c.s.close() } catch (_: Exception) {} }
        }
    }
}

/** Finds the other devices: advertises and browses `_hgmesh._tcp` with Android's own DNS-SD (the iPhone's Bonjour sees it). */
class MeshDiscovery(ctx: Context, private val link: NetLink, private val log: (String) -> Unit) {
    private val nsd = ctx.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val lock = (ctx.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)?.createMulticastLock("highground-mesh")
    private val found = ConcurrentHashMap<String, Pair<InetAddress, Int>>()
    private val queue = java.util.concurrent.LinkedBlockingQueue<NsdServiceInfo>()
    @Volatile private var running = false
    @Volatile private var resolving = false

    private val reg = object : NsdManager.RegistrationListener {
        override fun onServiceRegistered(i: NsdServiceInfo) { log("net advertising ${TYPE} as ${i.serviceName}") }
        override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) { log("net advertising FAILED code=$e") }
        override fun onServiceUnregistered(i: NsdServiceInfo) {}
        override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) {}
    }
    private val disc = object : NsdManager.DiscoveryListener {
        override fun onDiscoveryStarted(t: String) { log("net browsing $t") }
        override fun onDiscoveryStopped(t: String) {}
        override fun onStartDiscoveryFailed(t: String, e: Int) { log("net browsing FAILED code=$e") }
        override fun onStopDiscoveryFailed(t: String, e: Int) {}
        override fun onServiceFound(i: NsdServiceInfo) {
            if (i.serviceName == link.name) return
            log("net found service=${i.serviceName}")
            queue.offer(i); next()
        }
        override fun onServiceLost(i: NsdServiceInfo) { found.remove(i.serviceName); log("net lost service=${i.serviceName}") }
    }

    /** Android resolves one service at a time. */
    private fun next() {
        if (resolving) return
        val i = queue.poll() ?: return
        resolving = true
        @Suppress("DEPRECATION")
        nsd.resolveService(i, object : NsdManager.ResolveListener {
            override fun onResolveFailed(s: NsdServiceInfo, e: Int) { log("net resolve failed service=${s.serviceName} code=$e"); resolving = false; next() }
            override fun onServiceResolved(s: NsdServiceInfo) {
                @Suppress("DEPRECATION") val host = s.host
                if (host != null) { found[s.serviceName] = host to s.port; link.dial(host, s.port, s.serviceName) }
                resolving = false; next()
            }
        })
    }

    fun start() {
        running = true
        try { lock?.setReferenceCounted(false); lock?.acquire() } catch (e: Exception) { log("net multicast lock not taken: ${e.message}") }
        val info = NsdServiceInfo().apply { serviceName = link.name; serviceType = TYPE; port = link.port }
        try { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, reg) } catch (e: Exception) { log("net advertising FAILED: ${e.message}") }
        try { nsd.discoverServices(TYPE, NsdManager.PROTOCOL_DNS_SD, disc) } catch (e: Exception) { log("net browsing FAILED: ${e.message}") }
        // a device that was found but is not connected is dialed again every 3 s
        thread(isDaemon = true, name = "mesh-redial") {
            while (running) { Thread.sleep(3000); for ((n, a) in found) link.dial(a.first, a.second, n) }
        }
    }

    fun stop() {
        running = false
        try { nsd.unregisterService(reg) } catch (_: Exception) {}
        try { nsd.stopServiceDiscovery(disc) } catch (_: Exception) {}
        try { lock?.release() } catch (_: Exception) {}
        found.clear(); queue.clear()
    }

    companion object { const val TYPE = "_hgmesh._tcp" }
}

// MARK: - Privacy guard: personal details come out on the phone before anything is sent or given to a model

object PrivacyGuard {
    private val rules = listOf(
        "phone number" to Regex("""(\+?\d[\d\s().-]{7,}\d)"""),
        "email" to Regex("""[\w.+-]+@[\w-]+\.[\w.]+"""),
        "address" to Regex("""\b\d{1,5}\s+([A-Z][a-z]+\s){1,3}(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b\.?(,?\s*(Apt|Unit|#)\s*\w+)?"""),
        "name" to Regex("""\b([Mm]y name is|[Tt]his is|I am|I'm)\s+[A-Z][a-z]+(\s[A-Z][a-z]+)?\b[,.]?\s*"""),
        "name" to Regex("""\b(my (son|daughter|wife|husband|mother|father|mom|dad|brother|sister|friend|neighbor))\s+[A-Z][a-z]+\b"""),
    )
    data class Clean(val text: String, val removed: List<String>)
    fun scrub(text: String): Clean {
        var t = text; val removed = ArrayList<String>()
        for ((what, rx) in rules) {
            if (!rx.containsMatchIn(t)) continue
            if (what !in removed) removed.add(what)
            t = if (rx.pattern.startsWith("""\b(my (son""")) rx.replace(t) { it.groupValues[1] } else rx.replace(t, "")
        }
        t = t.replace(Regex("""\s{2,}"""), " ").replace(Regex("""\s+([,.])"""), "$1").trim()
        if (t.isNotEmpty()) t = t.replaceFirstChar { it.uppercase() }
        return Clean(t, removed)
    }
    private val street = Regex("""\s*\b(at|on|in|near)\s+(\d+\s+)?[A-Z][a-z]+(\s[A-Z][a-z]+)?\s+(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b\.?,?""")
    /** A street never rides along in a need, whatever a model wrote. */
    fun noStreet(s: String): String = street.replace(s, "")
}

// MARK: - What the owner sees

data class AgentLine(val id: Long, val who: String, val text: String, val engine: String = "", val ms: Int = 0)   // who: owner | mine | tool | other id
data class MeshCard(val id: String, val kind: String, val title: String, val detail: String, val status: String = "", val route: Boolean = false)
data class MeshPost(val id: String, val from: String, val text: String, val tag: String, val mine: Boolean)

/** One agent step: which engine answered. "Rules" = no model on this phone and no connection, so plain code did the step. */
class Thought(val json: JsonObject, val engine: String, val ms: Int) {
    fun s(k: String): String = json[k]?.jsonPrimitive?.contentOrNull?.trim() ?: ""
    fun b(k: String): Boolean = json[k]?.jsonPrimitive?.booleanOrNull ?: (s(k).lowercase() == "true")
}

object Mesh {
    var on by mutableStateOf(false); private set
    var peers by mutableStateOf(listOf<String>()); private set
    /** True when the agents in reach are reached over Bluetooth only (no Wi-Fi link to any of them). */
    var viaBle by mutableStateOf(false); private set
    var busy by mutableStateOf(false); private set
    val log = mutableStateListOf<AgentLine>()
    val cards = mutableStateListOf<MeshCard>()
    val posts = mutableStateListOf<MeshPost>()
    var lastScrub by mutableStateOf<String?>(null); private set
    /** Settings: may this phone's agent answer other agents from its owner's reports? */
    var shareReports by mutableStateOf(true)
    /** Demo: hold each incoming agent message this many seconds so a recording reads at real speed. */
    var pace = 0.0
    var showRoute = false
    /** Seconds of quiet after the last answer before the agent sums up (the iPhone uses the same 10 s). */
    var settleSec = 10.0

    var myId: String = "N-" + (0 until 4).map { "23456789ABCDEFGHJKMNPQRSTVWXYZ".random() }.joinToString("")
        private set
    var link: NetLink? = null; private set
    private var ble: BleLink? = null
    /** Set by the activity: asks the owner for the Nearby devices permission, then calls [startBle]. */
    var askBle: (() -> Unit)? = null
    private var discovery: MeshDiscovery? = null
    private val seen: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val told = ConcurrentHashMap<String, String>()
    private val openNeeds = CopyOnWriteArrayList<MeshMsg>()
    private val answers = ConcurrentHashMap<String, MutableList<Pair<String, String>>>()
    private val settle = ConcurrentHashMap<String, Job>()
    private val uplinked: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val gate = Mutex()
    private var lines = 0L
    private var lastAsk = 0L

    private fun now() = System.currentTimeMillis() / 1000.0
    private fun say(who: String, text: String, engine: String = "", ms: Int = 0) {
        synchronized(log) { log.add(AgentLine(++lines, who, text, engine, ms)); while (log.size > 120) log.removeAt(0) }
    }
    private fun put(c: MeshCard) { synchronized(cards) { val i = cards.indexOfFirst { it.id == c.id }; if (i >= 0) cards[i] = c else cards.add(0, c) } }
    fun coarse(v: Double): Double = roundAway(v * 100) / 100

    /** `ctx` null = no discovery (tests connect the link themselves). */
    fun start(ctx: Context?) {
        if (link != null) return
        if (ctx != null) {
            val p = ctx.getSharedPreferences("floodmap", Context.MODE_PRIVATE)
            p.getString("mesh.id", null)?.let { myId = it } ?: p.edit().putString("mesh.id", myId).apply()
            shareReports = p.getBoolean("mesh.shareReports", true)
            p.edit().putBoolean("mesh.on", true).apply()
        }
        val l = NetLink(myId) { flog.notice("[Flood] mesh $it") }
        l.onPeers = { peersChanged() }
        l.onData = { data, from -> App.scope.launch { received(data, from) } }
        l.start(); link = l
        if (ctx != null) discovery = MeshDiscovery(ctx, l) { flog.notice("[Flood] mesh $it") }.also { it.start() }
        on = true
        if (ctx != null) { if (BleLink.allowed(ctx)) startBle(ctx) else askBle?.invoke() }
        // The first Gemini call after a launch took over 8 s twice on Nov 29 (token exchange + cold connection) and the
        // agent fell back to rules. One tiny call now, so the owner's first message gets Gemini.
        if (ctx != null && Cloud.enabled && Store.online) App.scope.launch {
            val t0 = System.currentTimeMillis()
            try {
                withTimeout(25000) { Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(modelName = Cloud.modelName).generateContent("Reply with the single word ok.").text }
                flog.notice("[Flood] mesh cloud warm-up ok ms=${When.ms(t0)}")
            } catch (e: Throwable) { flog.notice("[Flood] mesh cloud warm-up failed ${e.javaClass.simpleName} ms=${When.ms(t0)}") }
        }
        flog.notice("[Flood] mesh started id=$myId")
    }

    /** Bluetooth link next to the Wi-Fi one, so the iPhone is reached with no Wi-Fi at all. */
    fun startBle(ctx: Context) {
        if (!on || ble != null || !BleLink.allowed(ctx)) return
        val b = BleLink(ctx.applicationContext, myId) { flog.notice("[Flood] mesh $it") }
        b.onPeers = { peersChanged() }
        b.onData = { data, from -> App.scope.launch { received(data, from) } }
        ble = b; b.start()
    }

    fun stop(ctx: Context? = null) {
        ble?.stop(); ble = null
        discovery?.stop(); discovery = null; link?.stop(); link = null; peers = emptyList(); on = false
        ctx?.getSharedPreferences("floodmap", Context.MODE_PRIVATE)?.edit()?.putBoolean("mesh.on", false)?.apply()
        flog.notice("[Flood] mesh stopped")
    }

    fun setShare(ctx: Context?, v: Boolean) {
        shareReports = v
        ctx?.getSharedPreferences("floodmap", Context.MODE_PRIVATE)?.edit()?.putBoolean("mesh.shareReports", v)?.apply()
        flog.notice("[Flood] mesh my agent may answer others = $v")
    }

    private fun peersChanged() {
        val net = link?.readyNames ?: emptyList(); val bt = ble?.readyNames ?: emptyList()
        val names = (net + bt).distinct().sorted()
        val more = names.size > peers.size
        peers = names
        viaBle = names.isNotEmpty() && net.isEmpty()
        flog.notice("[Flood] mesh peers=${names.size} ${names.joinToString(",")} (net=${net.size} ble=${bt.size})")
        if (more) {
            hello()
            for (m in openNeeds.takeLast(3)) if (now() - m.at < 900) { send(m); flog.notice("[Flood] mesh need re-sent to a new agent id=${m.id.take(8)}") }
        }
    }

    private fun send(m: MeshMsg, except: String? = null) {
        val d = JSON.encodeToString(MeshMsg.serializer(), m).toByteArray()
        link?.send(d, except); ble?.send(d, except)      // both links; the receiver drops an id it has already seen
    }

    /** Tell phones in reach that this phone is here, with its area only (about half a mile). */
    fun hello() {
        val p = Store.point ?: return
        val m = MeshMsg(id = UUID.randomUUID().toString(), kind = "hello", from = myId, ttl = 3, hops = 0, at = now(), lat = coarse(p.y), lon = coarse(p.x))
        seen.add(m.id); send(m)
    }

    // MARK: One agent step. Gemini through Firebase AI Logic when online, Gemini Nano through Firebase AI Logic's
    // on-device mode when the phone has it, and plain rules when there is neither (most Android phones, offline).

    private suspend fun think(instructions: String, prompt: String, fields: Map<String, Schema>, rules: () -> JsonObject?): Thought? {
        val t0 = System.currentTimeMillis()
        if (Cloud.enabled && Store.online && UI.askMode != AskMode.device) {
            try {
                val text = withTimeout(8000) {
                    Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(
                        modelName = Cloud.modelName,
                        generationConfig = generationConfig { responseMimeType = "application/json"; responseSchema = Schema.obj(fields) },
                        systemInstruction = content("system") { text(instructions) },
                    ).generateContent(prompt).text
                }
                parse(text)?.let { return Thought(it, "Gemini", When.ms(t0)) }
            } catch (e: Throwable) { flog.error("[Flood] mesh agent step: cloud failed ${e.javaClass.simpleName} -> on device") }
        }
        if (Assistant.nanoStatus == "available") {
            try {
                val resp = Assistant.nano()!!.generateContent(instructions + "\nReply with one JSON object only, with exactly these keys: " + fields.keys.joinToString(", ") + ".\n\n" + prompt)
                if (resp.inferenceSource == InferenceSource.ON_DEVICE) parse(resp.text)?.let { return Thought(it, "On device", When.ms(t0)) }
            } catch (e: Throwable) { flog.error("[Flood] mesh agent step: on-device model failed ${e.message} -> rules") }
        }
        return rules()?.let { Thought(it, "Rules", When.ms(t0)) }
    }

    private fun parse(text: String?): JsonObject? {
        val t = text ?: return null
        val a = t.indexOf('{'); val b = t.lastIndexOf('}')
        if (a < 0 || b <= a) return null
        return try { JSON.parseToJsonElement(t.substring(a, b + 1)) as? JsonObject } catch (_: Exception) { null }
    }

    private fun obj(vararg kv: Pair<String, Any>): JsonObject = JsonObject(kv.associate { (k, v) ->
        k to (if (v is Boolean) kotlinx.serialization.json.JsonPrimitive(v) else kotlinx.serialization.json.JsonPrimitive(v.toString())) })

    // MARK: Requester

    /** True for a line that asks: ends in a question mark or opens with a question word. A question is never filed as a report. */
    fun isQuestion(t: String): Boolean {
        val s = t.trim().lowercase()
        if (s.endsWith("?")) return true
        return s.substringBefore(" ") in setOf("is", "are", "can", "could", "does", "do", "did", "where", "who", "what", "when", "how", "which", "anyone", "anybody", "has", "have", "will", "should")
    }

    /** "I need to charge my phone" -> a typed need, sent to every agent in reach. `sos`: rescue, with the exact spot. */
    suspend fun ask(text: String, sos: Boolean = false) {
        val raw = text.trim()
        if (!on || raw.isEmpty() || busy) return
        if (System.currentTimeMillis() - lastAsk < 5000) return
        lastAsk = System.currentTimeMillis(); busy = true
        try {
            val t0 = System.currentTimeMillis()
            val clean = PrivacyGuard.scrub(raw)
            val t = clean.text
            lastScrub = if (clean.removed.isEmpty()) null else "Removed on this phone: ${clean.removed.joinToString(", ")}"
            flog.notice("[Flood] mesh privacy by=patterns removed=${clean.removed.joinToString(",")}")
            say("owner", raw)
            if (clean.removed.isNotEmpty()) say("tool", "privacy · removed ${clean.removed.joinToString(", ")} on this phone before sending")
            // An SOS goes out in the owner's own words: a model does not get to reinterpret a call for rescue.
            var need = MeshNeed(if (sos) "rescue" else "other", if (sos) "rescue" else t.take(40), if (sos) "now" else "today", t)
            var engine = ""; var ms = 0
            if (!sos) {
                val d = think(
                    "You are a person's agent on a phone-to-phone network between neighbors in a flood. You turn what your owner tells you into a short typed message for the other agents. Keep their meaning and the facts that matter. No names, no street names or addresses.",
                    "Your owner, in a flood, told you: \"$t\". Decide whether it is a need or a report, and write it so another agent can act on it.",
                    mapOf("kind" to Schema.enumeration(listOf("need", "report"), "need: the person asks for a thing or for help. report: the person tells neighbors what they see or know."),
                        "category" to Schema.enumeration(listOf("medical", "water", "food", "power", "transport", "shelter", "rescue", "other"), "Kind of help"),
                        "item" to Schema.string("The thing or help needed, 1 to 4 words"),
                        "urgency" to Schema.enumeration(listOf("now", "today", "later"), "How soon"),
                        "summary" to Schema.string("One short sentence another agent can act on. No names, no medical advice.")),
                ) { Rules.need(t) }
                if (d != null) {
                    if (d.s("kind") == "report" && !isQuestion(t)) { busy = false; lastAsk = 0; post(t, logged = true); return }
                    need = MeshNeed(d.s("category").ifEmpty { "other" }, d.s("item").ifEmpty { t.take(40) }, d.s("urgency").ifEmpty { "today" }, if (isQuestion(t)) t else PrivacyGuard.noStreet(d.s("summary").ifEmpty { t }))      // a question goes out in the owner's own words
                    engine = d.engine; ms = d.ms
                }
            }
            val p = Store.point
            var extra: String? = null
            if (sos) Store.report?.let { r -> (r.scenario(ScenarioKind.now)?.depthFt ?: r.scenario(ScenarioKind.forecast)?.depthFt)?.takeIf { it >= 0.1 }?.let { extra = "water at the spot: ${fmt(it, 1)} ft" } }
            // Area only (about half a mile); a rescue call carries the exact spot.
            val m = MeshMsg(id = UUID.randomUUID().toString(), kind = "need", from = myId, ttl = 4, hops = 0, at = now(), need = need, text = extra,
                lat = p?.let { if (sos) it.y else coarse(it.y) }, lon = p?.let { if (sos) it.x else coarse(it.x) })
            seen.add(m.id); send(m)
            told[m.id] = PrivacyGuard.noStreet(t)
            openNeeds.add(m)
            say("mine", if (!sos && isQuestion(need.summary)) "To all agents: my owner asks: ${need.summary}" else "To all agents: ${if (sos) "SOS · " else ""}need ${need.item} · ${need.urgency}. ${need.summary}" + (extra?.let { " · $it" } ?: ""), engine, ms)
            if (peers.isEmpty()) say("tool", "no agent in reach yet")
            flog.notice("[Flood] mesh need id=${m.id.take(8)} cat=${need.category} item=${need.item} urgency=${need.urgency} parsed_by=${engine.ifEmpty { "owner's words" }} peers=${peers.size} ms=${When.ms(t0)}")
            uplink(m)
        } finally { busy = false }
    }

    /** A report every agent in reach hears and relays, with the sender's area only. */
    suspend fun post(text: String, logged: Boolean = false) {
        val raw = text.trim()
        if (!on || raw.isEmpty()) return
        val clean = PrivacyGuard.scrub(raw)
        val t = clean.text
        if (!logged) {
            say("owner", raw)
            if (clean.removed.isNotEmpty()) say("tool", "privacy · removed ${clean.removed.joinToString(", ")} on this phone before sending")
        }
        lastScrub = if (clean.removed.isEmpty()) null else "Removed on this phone: ${clean.removed.joinToString(", ")}"
        val d = think("You label short neighborhood messages sent during a flood.", "Message: \"$t\"",
            mapOf("tag" to Schema.enumeration(listOf("danger", "road", "need", "offer", "info"), "What kind of message this is"))) { Rules.tag(t) }
        val tag = d?.s("tag")?.ifEmpty { "info" } ?: "info"
        val p = Store.point
        val m = MeshMsg(id = UUID.randomUUID().toString(), kind = "post", tag = tag, from = myId, ttl = 4, hops = 0, at = now(), text = t.take(280),
            lat = p?.let { coarse(it.y) }, lon = p?.let { coarse(it.x) })
        seen.add(m.id); send(m)
        synchronized(posts) { posts.add(0, MeshPost(m.id, myId, m.text ?: t, tag, true)) }
        say("mine", "To all agents: [$tag] ${m.text}", d?.engine ?: "", d?.ms ?: 0)
        flog.notice("[Flood] mesh post id=${m.id.take(8)} tag=$tag chars=${t.length} peers=${peers.size}")
    }

    // MARK: Every phone: relay, answer

    private suspend fun received(data: ByteArray, peer: String) {
        val m = try { JSON.decodeFromString(MeshMsg.serializer(), String(data)) } catch (e: Exception) { flog.error("[Flood] mesh message not read: ${e.message}"); return }
        if (!on || !seen.add(m.id)) return
        // Relay onward, one hop further, to everyone except where it came from.
        if (m.ttl > 0 && m.from != myId) send(m.copy(ttl = m.ttl - 1, hops = m.hops + 1), except = peer)
        if (pace > 0 && m.kind == "agent" && m.to == myId) delay((pace * 1000).toLong())
        gate.withLock { handle(m) }
    }

    private suspend fun handle(m: MeshMsg) {
        when (m.kind) {
            "hello" -> if (m.from != myId) flog.notice("[Flood] mesh hello from=${m.from} hops=${m.hops}")
            "post" -> {
                val t = m.text ?: return
                if (m.from == myId) return
                synchronized(posts) { posts.add(0, MeshPost(m.id, m.from, t, m.tag ?: "info", false)); while (posts.size > 200) posts.removeAt(posts.size - 1) }
                say(m.from, "[${m.tag ?: "info"}] $t")
                flog.notice("[Flood] mesh post received from=${m.from} tag=${m.tag ?: "info"} hops=${m.hops}")
            }
            "need" -> {
                val need = m.need ?: return
                if (m.from == myId) return
                flog.notice("[Flood] mesh need received id=${m.id.take(8)} cat=${need.category} hops=${m.hops} from=${m.from}")
                uplink(m)
                say(m.from, if (isQuestion(need.summary)) "Asks: ${need.summary}" else "Need ${need.item} · ${need.urgency}. ${need.summary}" + (m.text?.let { " · $it" } ?: ""))
                if (need.category == "rescue") {
                    // A rescue call is carried, never answered with a guess.
                    val r = MeshMsg(id = UUID.randomUUID().toString(), kind = "agent", tag = "ack", from = myId, ttl = 4, hops = 0, at = now(), replyTo = m.id, to = m.from,
                        text = if (Store.online) "I have your SOS and a connection: it is saved for responders now." else "I have your SOS. No connection here yet: I carry it and pass it to every agent I reach.")
                    seen.add(r.id); send(r)
                    say("mine", "To ${m.from}: ${r.text}")
                    return
                }
                // Answer from what my own owner reported, if any of it helps. The owner is not interrupted.
                if (!shareReports) { say("tool", "my owner switched answering off · passed along"); return }
                val notes = synchronized(posts) { posts.filter { it.mine }.take(8) }
                if (notes.isEmpty()) { say("tool", "check_my_owner's_reports → nothing to add · passed along"); return }
                val d = think("You are a person's agent on a phone-to-phone network between neighbors in a flood. Another agent asks for help. Answer only from your own owner's notes. If none helps, say so.",
                    "The other agent's need: ${need.item}. ${need.summary}\nYour owner's notes:\n" + notes.joinToString("\n") { "- [${it.tag}] ${it.text}" },
                    mapOf("helps" to Schema.boolean("True only if one of your owner's notes helps with this need"),
                        "answer" to Schema.string("What your owner knows that helps, one short sentence built only from the notes. Empty if nothing helps. No names, no home addresses."))) { Rules.know(need, notes.map { it.text }) }
                if (d == null || !d.b("helps") || d.s("answer").isEmpty()) { say("tool", "check_my_owner's_reports → nothing that helps · passed along"); return }
                val r = MeshMsg(id = UUID.randomUUID().toString(), kind = "agent", tag = "know", from = myId, ttl = 4, hops = 0, at = now(), replyTo = m.id, text = d.s("answer").take(240))
                seen.add(r.id); send(r)
                say("mine", "To all agents: my owner knows: ${d.s("answer")}", d.engine, d.ms)
                flog.notice("[Flood] mesh agent know sent for=${m.id.take(8)} engine=${d.engine} ms=${d.ms}")
            }
            "agent" -> {
                val nid = m.replyTo ?: return; val t = m.text ?: return
                if (m.from == myId) return
                when (m.tag) {
                    "ask" -> {
                        val mine = told[nid] ?: return
                        if (m.to != myId) return
                        say(m.from, t)
                        val d = think("You are a person's agent on a phone-to-phone network between neighbors in a flood. Another agent asks you a question about your owner's request. Tell it the facts your owner gave you. Never invent anything.",
                            "Your owner told you: \"$mine\"\nThe other agent asks: $t",
                            mapOf("facts" to Schema.string("One sentence with the facts your owner gave you. Only what your owner said. No names, no addresses."),
                                "answersQuestion" to Schema.boolean("True only if those facts answer the other agent's question"))) { obj("facts" to "My owner said: $mine", "answersQuestion" to false) }
                        var a = "My owner did not say more than the request."
                        if (d != null) a = d.s("facts") + if (d.b("answersQuestion")) "" else " That is all my owner told me."
                        a = PrivacyGuard.scrub(a).text
                        val r = MeshMsg(id = UUID.randomUUID().toString(), kind = "agent", tag = "answer", from = myId, ttl = 4, hops = 0, at = now(), replyTo = nid, to = m.from, text = a.take(200))
                        seen.add(r.id); send(r)
                        say("mine", "To ${m.from}: $a", d?.engine ?: "", d?.ms ?: 0)
                        flog.notice("[Flood] mesh agent answer to=${m.from} engine=${d?.engine ?: ""} ms=${d?.ms ?: 0}")
                    }
                    "know" -> {
                        // Knowledge is said to everyone. For my own need it also goes into the answer for my owner.
                        say(m.from, t)
                        flog.notice("[Flood] mesh agent know from=${m.from} hops=${m.hops} mine=${told[nid] != null}")
                        if (told[nid] == null) return
                        answers.getOrPut(nid) { CopyOnWriteArrayList() }.add(m.from to t)
                        settle[nid]?.cancel()
                        val wait = maxOf(settleSec, pace * 2.5)
                        settle[nid] = App.scope.launch { delay((wait * 1000).toLong()); gate.withLock { conclude(nid) } }
                    }
                    "ack" -> {
                        if (m.to != myId) return
                        say(m.from, t)
                        val list = answers.getOrPut(nid) { CopyOnWriteArrayList() }; list.add(m.from to t)
                        val n = list.size
                        put(MeshCard(nid, "info", "SOS carried by $n agent${if (n == 1) "" else "s"}", "Each one passes it on to every phone it reaches, until one has a connection.", "Call 911 too if you can."))
                    }
                }
            }
        }
    }

    /** The other agents have answered: put it together for my owner. Where to go is a public place, never a person. */
    private suspend fun conclude(nid: String) {
        val got = answers[nid]?.toList() ?: return
        val mine = told[nid] ?: return
        if (got.isEmpty()) return
        val t0 = System.currentTimeMillis()
        val d = think("You are a person's agent on a phone-to-phone network between neighbors in a flood. Other agents answered your owner's need with what their owners know. Tell your owner what that adds up to. Use only their replies. No medical advice.",
            "Your owner told you: \"$mine\"\nThe other agents replied:\n" + got.joinToString("\n") { "- ${it.first}: ${it.second}" },
            mapOf("summary" to Schema.string("One or two short sentences for your owner: what the other agents reported that answers the need. Only from their replies."),
                "place" to Schema.string("The public place an agent named where the need can be met, copied exactly as the agent wrote it. Empty if none was named."),
                "avoid" to Schema.string("A street or area the agents said to avoid, copied as written. Empty if none."))) { null }
        if (answers[nid]?.size != got.size) return      // another answer came in meanwhile: its own timer concludes
        val n = got.size
        var title = "What $n agent${if (n == 1) " knows" else "s know"}"; var status = ""; var route = false
        var detail: String
        if (d == null) {
            // No model on this phone and no connection: the agents' own lines are shown as they are, nothing is rephrased.
            say("tool", "no model on this phone to sum up · the agents' answers are shown as they came")
            detail = got.joinToString("\n") { "${it.first}: ${it.second}" }
        } else {
            say("mine", "For my owner: ${d.s("summary")}", d.engine, d.ms)
            detail = d.s("summary")
            if (d.s("avoid").isNotEmpty()) detail += "\nAvoid: ${d.s("avoid")}"
        }
        // A place counts only if it is a public shelter this phone already knows: then the phone routes there itself.
        val want = d?.s("place")?.lowercase() ?: ""
        val me = Store.point
        val sh = (Store.shelters?.value?.shelters ?: emptyList()).firstOrNull { s ->
            val nm = s.name.lowercase()
            (want.isNotEmpty() && (nm.contains(want) || want.contains(nm))) || got.any { it.second.lowercase().contains(nm) }
        }
        if (sh != null && me != null) {
            title = "Go to ${sh.name}"
            say("tool", "check_shelter → ${sh.name} · " + if (sh.inFloodZone) "inside the flood zone" else "outside the flood zone")
            val r = try { Router.route(me, Store.spotLabel, Pt(sh.lon, sh.lat), sh.name, RouteMode.of("walk")) } catch (e: Exception) { null }
            if (r != null) { status = Say.mi(r.meters) + " on foot, around the water"; route = true; say("tool", "route → $status") }
        }
        put(MeshCard(nid, "plan", title, detail, status, route))
        if (showRoute && route) App.scope.launch { delay(8000); UI.tab = 1 }
        flog.notice("[Flood] mesh concluded need=${nid.take(8)} agents=$n place=${sh?.name ?: ""} engine=${d?.engine ?: "none"} total_ms=${When.ms(t0)}")
    }

    /** The connection is back: requests made while offline are saved to Firestore now. */
    fun cameOnline() { if (on) for (m in openNeeds.takeLast(5)) uplink(m) }

    /** Any phone that is online saves the need to Firestore, so it leaves the dead zone (private to this user's account). */
    private fun uplink(m: MeshMsg) {
        val need = m.need ?: return
        if (!Store.online || !Cloud.enabled) return
        val uid = CloudStore.uid ?: return
        if (!uplinked.add(m.id)) return
        val doc = hashMapOf<String, Any>("kind" to m.kind, "from" to m.from, "hops" to m.hops, "at" to m.at, "category" to need.category, "item" to need.item,
            "urgency" to need.urgency, "summary" to need.summary, "relayed_by" to myId, "saved" to FieldValue.serverTimestamp())
        m.lat?.let { doc["lat"] = it }; m.lon?.let { doc["lon"] = it }
        FirebaseFirestore.getInstance().document("users/$uid/mesh/${m.id}").set(doc)
            .addOnSuccessListener { flog.notice("[Flood] mesh uplink firestore ok id=${m.id.take(8)} hops=${m.hops}"); say("tool", "saved to Firestore · this phone has a connection") }
            .addOnFailureListener { flog.error("[Flood] mesh uplink failed: ${it.message}") }
    }

    /** Tests only: forget everything. */
    fun reset() { stop(); log.clear(); cards.clear(); posts.clear(); seen.clear(); told.clear(); openNeeds.clear(); answers.clear(); settle.clear(); lastAsk = 0; busy = false }

    /** The steps as plain code, for a phone with no model and no connection. Nothing is invented: the owner's words go out as they are. */
    object Rules {
        private fun has(s: String, vararg w: String) = w.any { s.contains(it) }
        fun need(t: String): JsonObject {
            val s = t.lowercase()
            val asks = has(s, "need", "help", "where", "looking for", "anyone", "can i", "can someone", "?", "stuck", "out of")
            val cat = when {
                has(s, "inhaler", "medic", "insulin", "doctor", "hurt", "bleeding") -> "medical"
                has(s, "charge", "charger", "power", "battery", "electric", "generator") -> "power"
                has(s, "water to drink", "drinking water", "bottled") -> "water"
                has(s, "food", "eat", "formula", "meal") -> "food"
                has(s, "ride", "car", "drive", "boat") -> "transport"
                has(s, "shelter", "place to stay", "dry") -> "shelter"
                else -> "other"
            }
            val item = when (cat) { "power" -> "phone charging"; "medical" -> "medical supplies"; "water" -> "drinking water"; "food" -> "food"; "transport" -> "a ride"; "shelter" -> "a dry place"; else -> t.take(40) }
            return obj("kind" to if (asks) "need" else "report", "category" to cat, "item" to item, "urgency" to if (has(s, "now", "urgent", "emergency")) "now" else "today", "summary" to t)
        }
        fun tag(t: String): JsonObject {
            val s = t.lowercase()
            return obj("tag" to when {
                has(s, "wire", "fire", "gas", "danger", "deep", "rising", "collapsed") -> "danger"
                has(s, "road", "street", "bridge", "blocked", "closed", "underpass") && !has(s, "open with", "is open") -> "road"
                has(s, "open", "has power", "can share", "available", "free ") -> "offer"
                has(s, "need", "looking for") -> "need"
                else -> "info"
            })
        }
        private val stop = setOf("need", "needs", "have", "with", "that", "this", "here", "there", "from", "they", "them", "what", "where", "when", "today", "some", "someone", "phone", "other", "about")
        private val same = listOf(setOf("charge", "charging", "charger", "power", "electricity", "outlet", "outlets", "battery", "generator"),
            setOf("water", "drinking", "bottled"), setOf("food", "meal", "meals", "eat", "kitchen"), setOf("inhaler", "medical", "medicine", "pharmacy", "clinic", "nurse"),
            setOf("shelter", "dry", "beds", "cots", "stay"))
        private fun words(s: String): Set<String> {
            val w = Regex("[a-z]{4,}").findAll(s.lowercase()).map { it.value }.filter { it !in stop }.toMutableSet()
            for (g in same) if (w.any { it in g }) w.addAll(g)
            return w
        }
        /** The owner's note that shares the most words with the need, passed on word for word. */
        fun know(need: MeshNeed, notes: List<String>): JsonObject {
            val want = words(need.item + " " + need.summary + " " + need.category)
            val best = notes.map { it to words(it).intersect(want).size }.maxByOrNull { it.second }
            return if (best != null && best.second > 0) obj("helps" to true, "answer" to best.first) else obj("helps" to false, "answer" to "")
        }
    }
}
