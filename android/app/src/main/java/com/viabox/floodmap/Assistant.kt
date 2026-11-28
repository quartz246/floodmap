package com.viabox.floodmap

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.google.firebase.Firebase
import com.google.firebase.ai.GenerativeModel
import com.google.firebase.ai.InferenceMode
import com.google.firebase.ai.InferenceSource
import com.google.firebase.ai.OnDeviceConfig
import com.google.firebase.ai.OnDeviceModelStatus
import com.google.firebase.ai.ai
import com.google.firebase.ai.type.FunctionDeclaration
import com.google.firebase.ai.type.FunctionResponsePart
import com.google.firebase.ai.type.GenerativeBackend
import com.google.firebase.ai.type.Schema
import com.google.firebase.ai.type.Tool
import com.google.firebase.ai.type.content
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

// MARK: - Facts for one question (built from local data; the tools only read it). Port of ios/FloodMap/Assistant.swift.

data class AskContext(val place: String, val zone: String, val water: String, val shelters: String, val gauges: String,
                      val todo: Map<String, String>, val online: Boolean)

enum class AskSource(val badge: String) {
    cloud("CLOUD"), nano("ON DEVICE · GEMINI NANO"), rules("ON DEVICE (no AI model on this phone)")
}

enum class AskMode(val label: String) { auto("Auto"), device("On device"), cloud("Cloud") }

/** Which tools answered the current question. */
object ToolLog {
    private val names = ArrayList<String>()
    @Synchronized fun reset() = names.clear()
    @Synchronized fun add(n: String) { names.add(n) }
    val all: List<String> @Synchronized get() = names.toList()
}

/** One tool pick by the offline classifier. */
data class ToolCall(val name: String, val args: Map<String, String> = emptyMap())

object Assistant {
    const val cloudTimeoutMs = 12_000L

    fun instructions(c: AskContext): String = """
        You are HighGround, a flood safety assistant on an Android phone, used during floods, often with no internet.
        The user is at: ${c.place}.
        Call the tool that answers the question. Each tool returns ready sentences.
        Answer with the relevant tool sentence or sentences copied word for word, joined if needed.
        Do not change, round, convert or add any number, and do not add advice that no tool gave.
        Answer the question first. Plain text, no lists, no markdown.
    """.trimIndent()

    /** Every tool text is a ready `say` sentence from Say.kt: deterministic numbers, labelled units. */
    fun context(s: Store, question: String = ""): AskContext {
        val r = s.report
        val here = s.alertsHere
        val warning = here.any { it.isFlood && it.event.contains("warning", ignoreCase = true) }
        val nowOrForecast = listOfNotNull(r?.scenario(ScenarioKind.now)?.depthFt, r?.scenario(ScenarioKind.forecast)?.depthFt).maxOrNull()
        val q = question.lowercase()
        val asked = listOf("help", "trapped", "emergency", "911", "danger", "drowning", "stuck").any { q.contains(it) }
        val urgent = Say.urgent(warning, nowOrForecast, asked)
        val alerts = here.filter { it.isFlood }.take(2).map { a -> a.event + (a.endDate?.let { " until " + When.short(it) } ?: "") }

        val zone = Say.zone(r?.zone?.zone, r?.zone?.subtype ?: "", r?.bfe?.ft ?: r?.zone?.bfe, alerts, urgent)
        val labels = mapOf(ScenarioKind.base to "100-year flood", ScenarioKind.forecast to "forecast crest", ScenarioKind.now to "water now", ScenarioKind.record to "record crest")
        val water = r?.let { rep -> Say.water(ScenarioKind.entries.map { k -> (labels[k] ?: k.name) to rep.scenario(k)?.depthFt }) } ?: "No location yet."

        var shelters = "No shelter data for this spot."
        val p = s.point
        val first = s.nearestShelters(1).firstOrNull()
        if (p != null && first != null) {
            val (sh, m) = first
            shelters = Say.shelter(sh.title, m, Geo.bearing(p, sh.pt), null, sh.open, sh.inFloodplain, if (sh.inFloodZone) sh.fld_zone else null, sh.orgName)
        }

        val gs = (r?.gauges ?: emptyList()).take(2).map { n ->
            val g = n.gauge; val c = g.crest()
            Say.gauge(g.name, g.latest?.v, c?.v, c?.date?.let { When.short(it) }, g.categories.minor, g.worst.label)
        }
        val gauges = if (gs.isEmpty()) "No gauges near this spot in the saved data." else gs.joinToString(" ")

        val g = s.guidance
        val lead = if (urgent) Say.urgentLine + " " else ""
        val todo = mapOf(
            "general" to lead + (g?.now?.drop(1)?.take(2)?.joinToString(" ") ?: "") + " " + (g?.facts?.firstOrNull() ?: ""),
            "driving" to (g?.driving?.take(2)?.joinToString(" ") ?: "") + " " + (g?.facts?.drop(2)?.firstOrNull() ?: ""),
            "trapped" to Say.urgentLine + " " + (g?.trapped?.take(2)?.joinToString(" ") ?: ""),
            "evacuating" to lead + (g?.now?.firstOrNull() ?: "") + " " + (g?.driving?.firstOrNull() ?: ""),
            "after" to (g?.water ?: emptyList()).take(2).joinToString(" "),
        )
        val regionName = r?.region?.let { ", " + it.name } ?: ""
        return AskContext(s.spotLabel + regionName, zone, water, shelters, gauges, todo, s.online)
    }

    /** Shelter sentence with straight-line AND road distance (nearest by flood-avoiding route). */
    suspend fun shelterSay(): String? {
        val p = Store.point ?: return null
        val r = Router.routeToNearestShelter(p, Store.spotLabel, RouteMode.drive) ?: return null
        val sh = (Store.shelters?.value?.shelters ?: emptyList()).minByOrNull { Geo.dist(it.pt, r.to) } ?: return null
        val skipped = Router.lastSkippedInZone
        return Say.shelter(sh.title, Geo.dist(p, r.to), Geo.bearing(p, r.to), r.meters, sh.open, sh.inFloodplain, if (sh.inFloodZone) sh.fld_zone else null, sh.orgName,
            if (skipped > 0) "Skipped $skipped closer site${if (skipped == 1) "" else "s"} in a FEMA flood zone." else null)
    }

    /** Runs one tool against the local data (the same 6 tools the cloud model and the iPhone's models call). */
    suspend fun runTool(name: String, args: Map<String, String>, c: AskContext): String {
        flog.notice("[Flood] tool $name called ${args.entries.joinToString(" ") { "${it.key}=${it.value}" }}")
        return when (name) {
            "my_zone" -> { ToolLog.add("my_zone"); c.zone }
            "water_height_at_me" -> { ToolLog.add("water_height_at_me(${args["scenario"] ?: "all"})"); c.water }
            "nearest_shelter" -> { ToolLog.add("nearest_shelter"); shelterSay() ?: c.shelters }
            "gauge_status" -> { ToolLog.add("gauge_status"); c.gauges }
            "what_to_do" -> { val sit = args["situation"] ?: "general"; ToolLog.add("what_to_do($sit)"); c.todo[sit] ?: c.todo["general"] ?: "" }
            "route" -> { ToolLog.add("route"); Router.toolRoute(args["from"] ?: "here", args["to"] ?: "nearest shelter", args["mode"] ?: "drive") }
            else -> "Unknown tool $name."
        }
    }

    // MARK: offline intent routing (no model at all): keywords -> the same tools

    private val routeWords = listOf("route", "directions", "how do i get", "way to", "drive to", "walk to", "get to", "take me", "navigate", "go to")

    /** Same keyword order as the iPhone's no-model fallback, plus a destination parser so the route tool still runs offline. */
    fun classify(q: String): ToolCall {
        val s = q.lowercase().trim().trimEnd('?', '.', '!')
        fun has(w: List<String>) = w.any { s.contains(it) }
        if (has(routeWords) || (s.contains("there") && has(listOf("safely", "safe way", "get there")))) {
            val mode = if (has(listOf("walk", "on foot"))) "walk" else "drive"
            val dest = Regex("""(?:route|directions|way|drive|walk|get|go|navigate|take me)\s+(?:me\s+)?(?:to|towards?)\s+(?:the\s+)?(.+)$""").find(s)?.groupValues?.get(1)?.trim()
            val to = when {
                dest == null || dest.isEmpty() || dest == "there" || dest.startsWith("it") || s.contains("shelter") -> "nearest shelter"
                else -> dest.removeSuffix(" safely").removeSuffix(" now").trim()
            }
            return ToolCall("route", mapOf("from" to "here", "to" to to, "mode" to mode))
        }
        if (has(listOf("shelter", "where should i go", "evacuat", "safe place"))) return ToolCall("nearest_shelter")
        if (has(listOf("deep", "high", "height", "how much water", "waist", "depth"))) {
            val sc = when { s.contains("forecast") -> "forecast"; s.contains("now") -> "now"; s.contains("record") -> "record"; s.contains("100") -> "100-year"; else -> "all" }
            return ToolCall("water_height_at_me", mapOf("scenario" to sc))
        }
        if (has(listOf("river", "gauge", "rising", "crest", "tide"))) return ToolCall("gauge_status")
        if (has(listOf("drive", "car", "road"))) return ToolCall("what_to_do", mapOf("situation" to "driving"))
        if (has(listOf("trapped", "stuck", "attic", "roof"))) return ToolCall("what_to_do", mapOf("situation" to "trapped"))
        if (has(listOf("after", "clean", "go back home", "return home"))) return ToolCall("what_to_do", mapOf("situation" to "after"))
        if (has(listOf("do", "should", "safe", "help"))) return ToolCall("what_to_do", mapOf("situation" to "general"))
        return ToolCall("my_zone")
    }

    // MARK: Firebase AI Logic: cloud Gemini with the 6 tools; Gemini Nano on device when the phone has it

    private fun declarations(): List<FunctionDeclaration> {
        val place = mapOf("place" to Schema.string("Leave empty. The app always uses the user's current spot."))
        return listOf(
            FunctionDeclaration("my_zone", "FEMA flood zone and risk at the user's spot, ground elevation, and active NWS flood alerts there.", place, listOf("place")),
            FunctionDeclaration("water_height_at_me", "How deep flood water could get at the user's spot (feet, and compared with an adult 5'9\"), for the FEMA 100-year flood, the NWS forecast crest, the water level now, or the record crest, with method and uncertainty.",
                mapOf("scenario" to Schema.enumeration(listOf("100-year", "forecast", "now", "record", "all"), "Which flood to check"))),
            FunctionDeclaration("nearest_shelter", "Nearest emergency shelters to the user: name, distance, direction, address, whether FEMA reports them open, and flood-area warnings.", place, listOf("place")),
            FunctionDeclaration("gauge_status", "NOAA river and tide gauges near the user: water level now, forecast crest, flood category, and what NWS says happens at that level.", place, listOf("place")),
            FunctionDeclaration("what_to_do", "Official flood safety actions (NWS, FEMA, Ready.gov) for the user's situation.",
                mapOf("situation" to Schema.enumeration(listOf("general", "driving", "trapped", "evacuating", "after"), "The user's situation"))),
            FunctionDeclaration("route", "Directions between two places that avoid flooded roads and FEMA flood zones, computed on the phone from the saved road map. Use for 'how do I get to', 'route to the shelter', 'safe way to'.",
                mapOf("from" to Schema.string("Start: 'here' for the user's current spot, or a place, street, address or 'lat,lon'"),
                    "to" to Schema.string("Destination: a place, street, address, 'lat,lon', or 'nearest shelter'"),
                    "mode" to Schema.enumeration(listOf("drive", "walk"), "Travel mode"))),
        )
    }

    private fun cloudModel(c: AskContext): GenerativeModel =
        Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(
            modelName = Cloud.modelName,
            tools = listOf(Tool.functionDeclarations(declarations())),
            systemInstruction = content("system") { text(instructions(c)) },
        )

    @Volatile private var nanoModel: GenerativeModel? = null
    var nanoStatus by mutableStateOf("checking")
        private set

    internal fun nano(): GenerativeModel? {
        if (!Cloud.enabled) return null
        nanoModel?.let { return it }
        return try {
            Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(
                modelName = Cloud.modelName,
                onDeviceConfig = OnDeviceConfig(InferenceMode.ONLY_ON_DEVICE),
            ).also { nanoModel = it }
        } catch (e: Throwable) { flog.error("[Flood] on-device model setup failed: ${e.message}"); null }
    }

    /** Gemini Nano (AICore) through Firebase AI Logic's on-device mode. Optional: most phones answer UNAVAILABLE. */
    suspend fun checkNano(): Boolean {
        val st = try { nano()?.onDeviceExtension?.checkStatus() } catch (e: Throwable) { flog.notice("[Flood] on-device model check failed: ${e.javaClass.simpleName} ${e.message}"); null }
        val ok = st == OnDeviceModelStatus.AVAILABLE
        withContext(Dispatchers.Main) {
            nanoStatus = when (st) {
                OnDeviceModelStatus.AVAILABLE -> "available"
                OnDeviceModelStatus.DOWNLOADABLE -> "downloadable"
                OnDeviceModelStatus.DOWNLOADING -> "downloading"
                else -> "unavailable"
            }
        }
        flog.notice("[Flood] on-device model (Gemini Nano via Firebase AI Logic) status=${st ?: "unavailable"}")
        return ok
    }

    fun modelStatus(): String = when (nanoStatus) {
        "available" -> "Gemini Nano on this phone: ready (works offline)"
        "downloading" -> "Gemini Nano downloading; offline answers come from the saved flood data meanwhile"
        "checking" -> "Checking for an on-device model…"
        else -> "No on-device AI model on this phone: offline answers are built from the saved flood data${if (Cloud.enabled) "; online questions go to Gemini in the cloud" else ""}"
    }

    private suspend fun askCloud(q: String, c: AskContext): String = withTimeout(cloudTimeoutMs) {
        val t0 = System.currentTimeMillis()
        flog.notice("[Flood] cloud call start model=${Cloud.modelName}")
        val chat = cloudModel(c).startChat(emptyList())
        var resp = chat.sendMessage(q)
        var rounds = 0
        while (resp.functionCalls.isNotEmpty() && rounds < 4) {
            rounds++
            val parts = resp.functionCalls.map { fc ->
                val args = fc.args.mapValues { (it.value as? JsonPrimitive)?.contentOrNull ?: it.value.toString() }
                val out = runTool(fc.name, args, c)
                FunctionResponsePart(fc.name, JsonObject(mapOf("say" to JsonPrimitive(out))), fc.id)
            }
            resp = chat.sendMessage(content("function") { parts.forEach { part(it) } })
        }
        flog.notice("[Flood] cloud call ok in ${When.ms(t0)} ms rounds=$rounds source=${resp.inferenceSource}")
        resp.text?.trim()?.takeIf { it.isNotEmpty() } ?: throw IllegalStateException("empty cloud answer")
    }

    /** Gemini Nano has no tool calling here: the classifier picks the tool, Nano phrases the answer from its sentence. */
    private suspend fun askNano(q: String, c: AskContext): String {
        val call = classify(q)
        val facts = runTool(call.name, call.args, c)
        val prompt = instructions(c) + "\n\nTool ${call.name} returned:\n" + facts + "\n\nQuestion: " + q
        val resp = nano()!!.generateContent(prompt)
        if (resp.inferenceSource != InferenceSource.ON_DEVICE) throw IllegalStateException("not answered on device")
        return resp.text?.trim()?.takeIf { it.isNotEmpty() } ?: throw IllegalStateException("empty on-device answer")
    }

    /** Cloud when online (richer answer); Gemini Nano offline when the phone has it; otherwise the code-built tool
     *  sentences picked by keywords. The app never goes silent. */
    suspend fun ask(q: String, s: Store, mode: AskMode): Triple<String, AskSource, Int> {
        val t0 = System.currentTimeMillis()
        ToolLog.reset()
        val c = withContext(Dispatchers.Main) { context(s, q) }
        val cloudOK = Cloud.enabled && s.online
        val device = nanoStatus == "available"
        flog.notice("[Flood] ask start chars=${q.length} mode=${mode.name} online=${s.online} cloud=${Cloud.enabled} device_model=$device")
        if (mode != AskMode.device && cloudOK) {
            try {
                val text = askCloud(q, c)
                flog.notice("[Flood] ask answered CLOUD in ${When.ms(t0)} ms chars=${text.length}")
                return Triple(text, AskSource.cloud, When.ms(t0))
            } catch (e: Throwable) {
                flog.error("[Flood] ask cloud failed after ${When.ms(t0)} ms: ${e.javaClass.simpleName} ${e.message} -> on-device")
                ToolLog.reset()
            }
        }
        if (device && (mode != AskMode.cloud || !cloudOK)) {
            try {
                val text = askNano(q, c)
                flog.notice("[Flood] ask answered ON DEVICE (Gemini Nano) in ${When.ms(t0)} ms chars=${text.length}")
                return Triple(text, AskSource.nano, When.ms(t0))
            } catch (e: Throwable) {
                flog.error("[Flood] ask on-device failed after ${When.ms(t0)} ms: ${e.message} -> data only")
                ToolLog.reset()
            }
        }
        val call = classify(q)
        val text = runTool(call.name, call.args, c)
        flog.notice("[Flood] ask answered ON DEVICE (no model, ${call.name}) in ${When.ms(t0)} ms")
        return Triple(text, AskSource.rules, When.ms(t0))
    }
}

data class ChatLine(val id: Long, val mine: Boolean, val text: String, val source: AskSource? = null, val ms: Int? = null, val tools: List<String> = emptyList())

/** The conversation, shared so launch extras (ASK / ASKS) can drive it. */
object AskModel {
    val lines = mutableStateListOf<ChatLine>()
    var busy by mutableStateOf(false)
    private var nextId = 0L

    suspend fun ask(q: String, mode: AskMode, speak: Boolean) {
        val text = q.trim()
        if (text.isEmpty() || busy) return
        withContext(Dispatchers.Main) { lines.add(ChatLine(nextId++, true, text)); busy = true }
        Speaker.stop()
        val (answer, src, ms) = Assistant.ask(text, Store, mode)
        val tools = ToolLog.all
        withContext(Dispatchers.Main) { lines.add(ChatLine(nextId++, false, answer, src, ms, tools)); busy = false }
        val source = when (src) { AskSource.cloud -> "cloud"; AskSource.nano -> "on-device-nano"; AskSource.rules -> "on-device-no-model" }
        flog.notice("[Flood] ask q=$text source=$source tools=[${tools.joinToString(",")}] ms=$ms answer=${answer.replace("\n", " ")}")
        if (speak) Speaker.say(answer)
    }
}
