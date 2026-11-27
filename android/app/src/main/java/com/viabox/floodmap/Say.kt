package com.viabox.floodmap

import kotlin.math.max

// Ready-to-speak sentences built in code (port of ios/FloodMap/Say.swift, word for word). Every assistant tool
// returns one `say` line; a model only picks and joins them, so numbers, units and labels are identical on the
// iPhone, on Android (cloud Gemini, Gemini Nano, or no model at all) and on the web. Pure functions, unit-tested.

object Depth {
    const val adultFt = 5.75  // 5'9"
    const val doorFt = 80.0 / 12

    /** Body landmarks for a 5'9" adult, in feet above the ground (Remote Config "depth_bands" can replace them). */
    @Volatile var marks: List<Pair<String, Double>> = listOf("ankle" to 0.4, "knee" to 1.6, "waist" to 3.3, "chest" to 4.2, "shoulder" to 4.7, "neck" to 5.0, "head" to 5.75)

    private fun cap(s: String) = capitalized(s)

    /** Where the water reaches on a 5'9" adult. Between two landmarks it names both ("Chest to shoulder-deep");
     *  a landmark is the upper bound of its band, so 4.7 ft is chest to shoulder, not neck. */
    fun band(ft: Double): String {
        if (ft < 0.05) return "Dry at ground level"
        val m = marks
        for (i in m.indices) {
            if (ft <= m[i].second) {
                if (i == 0) return "${cap(m[0].first)}-deep"
                if (m[i].first == "head") return "${cap(m[i - 1].first)}-deep, over the mouth"
                return "${cap(m[i - 1].first)} to ${m[i].first}-deep"
            }
        }
        return "Over an adult's head"
    }

    fun phrase(ft: Double): String = if (ft < 0.05) "Dry at ground level" else "${feet(ft)}: ${band(ft).lowercase()} on an adult"

    fun feet(ft: Double): String {
        if (ft < 1 && ft > 0) return "${roundAway(ft * 12).toInt()} in"
        return "${fmt(ft, 1)} ft"
    }

    /** One line on cars, from NWS Turn Around Don't Drown numbers. */
    fun carLine(ft: Double): String? = when {
        ft >= 2 -> "2 ft of moving water carries away most vehicles, even SUVs and pickups."
        ft >= 1 -> "1 ft of moving water floats most cars."
        ft >= 0.5 -> "6 in of water reaches the bottom of most cars: stalling, loss of control."
        else -> null
    }
}

object Say {
    /** Miles with a fixed format: "0.48 mi" under 1 mile, "2.3 mi" above. */
    fun mi(meters: Double): String {
        val m = meters / 1609.344
        return if (m < 0.05) "under 0.1 mi" else (if (m < 1) fmt(m, 2) else fmt(m, 1)) + " mi"
    }

    fun minutes(seconds: Double): String = "about ${max(1, roundAway(seconds / 60).toInt())} min"

    /** my_zone. `alerts` are pre-formatted "Coastal Flood Warning until 6:00 AM". */
    fun zone(zone: String?, subtype: String, bfe: Double?, alerts: List<String>, urgent: Boolean): String {
        val z = (zone ?: "").uppercase(); val sub = subtype.uppercase()
        val bfeText = bfe?.let { " Base flood elevation ${fmt(it, 0)} ft." } ?: ""
        var s = when {
            zone == null -> "There is no FEMA flood zone data for this spot."
            sub.contains("FLOODWAY") -> "You're in the regulatory floodway of zone $z, where floodwater is deepest and fastest (high risk).$bfeText"
            z.startsWith("V") -> "You're in zone $z, the 1%-a-year coastal flood zone with waves (high risk).$bfeText"
            z.startsWith("A") -> "You're in zone $z, the 1%-a-year flood zone (high risk).$bfeText"
            z == "X" && sub.contains("0.2") -> "You're in zone X (shaded), the 0.2%-a-year (500-year) flood area (moderate risk)."
            z == "X" -> "You're in zone X, minimal flood risk on FEMA's map."
            else -> "You're in FEMA zone $z."
        }
        s += if (alerts.isEmpty()) " No flood alert is active here." else " Active: ${alerts.joinToString("; ")}."
        if (urgent) s += " $urgentLine"
        return s
    }

    const val urgentLine = "Get to higher ground now; call 911 if you are in danger."

    /** 911 / higher ground only when a warning is active here AND water now or forecast reaches knee-deep
     *  (1.6 ft) at this spot, or when the person asks for help. */
    fun urgent(warningActive: Boolean, depthNowOrForecast: Double?, askedForHelp: Boolean): Boolean =
        askedForHelp || (warningActive && (depthNowOrForecast ?: 0.0) >= 1.6)

    /** water_height_at_me: scenario depths only, never gauge stages. */
    fun water(scenarios: List<Pair<String, Double?>>): String =
        scenarios.joinToString("; ") { (label, d) ->
            when {
                d == null -> "$label: no estimate here"
                d < 0.05 -> "$label: dry here (water stays ${Depth.feet(-d)} below ground)"
                else -> "$label: about ${Depth.feet(d)} at this spot (${Depth.band(d).lowercase()} on an adult)"
            }
        } + "."

    /** nearest_shelter. */
    fun shelter(name: String, straightMeters: Double, bearing: String, roadMeters: Double?, open: Boolean, inFloodArea: Boolean,
                floodZone: String? = null, org: String? = null, skipped: String? = null): String {
        var s = "Nearest shelter: $name, ${mi(straightMeters)} away (straight line) to the $bearing"
        if (roadMeters != null) s += ", ${mi(roadMeters)} by road"
        s += if (open) "; reported OPEN by FEMA" else "; a designated shelter, not reported open by FEMA; call 211 to confirm"
        if (org != null) s += " (run by $org)"
        s += "."
        if (floodZone != null) s += " Warning: it is in FEMA flood zone $floodZone."
        else if (inFloodArea) s += " FEMA lists this site in a flood or surge area."
        if (skipped != null) s += " $skipped"
        return s
    }

    private fun pl(n: Int) = if (n == 1) "" else "s"

    /** Route card summary and the route tool's sentence (same logic, so the card never contradicts the counts). */
    fun route(to: String, meters: Double, seconds: Double, mode: String, blocked: Int, zone: Int, avoided: Int, why: String,
              underwaterAvoided: Int = 0, underwaterUsed: Int = 0, inund: String = ""): String {
        var s = "$to: ${mi(meters)} by road, ${minutes(seconds)} ${if (mode == "walk") "walking" else "driving"}"
        if (inund.isNotEmpty()) {
            // inundation map in use: only streets the map puts under water count as flooded
            s += if (underwaterAvoided > 0) ", avoids $underwaterAvoided street segment${pl(underwaterAvoided)} forecast to be underwater at the crest ($inund)"
            else ", no street on the direct way is forecast underwater ($inund)"
            if (underwaterUsed > 0) s += "; still crosses $underwaterUsed forecast underwater (no dry way exists)"
            else if (zone > 0) s += "; $zone segment${pl(zone)} in a FEMA flood zone but not forecast underwater"
            return s + "." + (if (why.isEmpty()) "" else " $why")
        }
        if (blocked > 0) {
            s += if (avoided > 0) ", avoids $avoided flooded road segment${pl(avoided)} but still passes $blocked that may be flooded (no fully dry way exists)"
            else ", passes $blocked road segment${pl(blocked)} that may be flooded (no fully dry way exists)"
        } else if (avoided > 0) {
            s += ", avoids $avoided flooded road segment${pl(avoided)}"
            if (zone > 0) s += "; $zone segment${pl(zone)} still in a FEMA flood zone"
        } else if (zone > 0) {
            s += ", passes $zone segment${pl(zone)} in a FEMA flood zone (no active flooding reported there)"
        } else {
            s += ", no flooded or flood-zone segments"
        }
        return s + "." + (if (why.isEmpty()) "" else " $why")
    }

    /** gauge_status: stages are labelled as gauge stage, never as depth. */
    fun gauge(name: String, nowStage: Double?, crestStage: Double?, crestWhen: String?, floodStage: Double?, category: String): String {
        var s = "$name: gauge stage"
        if (nowStage != null) s += " ${fmt(nowStage, 1)} ft now"
        if (crestStage != null) s += ", forecast crest ${fmt(crestStage, 1)} ft${crestWhen?.let { " ($it)" } ?: ""}"
        if (floodStage != null) s += "; flood stage is ${fmt(floodStage, 1)} ft"
        return s + " (${category.lowercase()}). Gauge stage is the river or tide height at the gauge, not the depth at your spot."
    }
}
