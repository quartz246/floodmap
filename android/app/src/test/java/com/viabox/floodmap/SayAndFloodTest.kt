package com.viabox.floodmap

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.BeforeClass
import org.junit.Test
import java.io.File

/** Same checks as ios/tests/main.swift (the iPhone's Say tests), plus the Hoboken demo place end to end on the real
 *  pack files (ios/FloodMap/Resources/pack, the same bytes the APK ships). */
class SayAndFloodTest {
    companion object {
        @BeforeClass @JvmStatic fun setup() {
            val d = listOf(File("../../ios/FloodMap/Resources/pack"), File("../ios/FloodMap/Resources/pack")).first { it.exists() }
            Pack.testDir = d
        }
    }

    private fun check(got: String, contains: List<String>, not: List<String> = emptyList()) {
        println(got)
        contains.forEach { assertTrue("missing '$it' in: $got", got.contains(it)) }
        not.forEach { assertFalse("unexpected '$it' in: $got", got.contains(it)) }
    }

    @Test fun iosSayChecks() {
        val ground = 4.51; val bfe = 9.0; val off = -2.77
        val base = bfe - ground; val now = 3.78 + off - ground; val crest = 6.9 + off - ground; val record = 13.88 + off - ground
        for (warning in listOf(true, false)) {
            val urgent = Say.urgent(warning, maxOf(now, crest), false)
            val alerts = if (warning) listOf("Coastal Flood Warning until 6:00 AM") else emptyList()
            check(Say.zone("AE", "", bfe, alerts, urgent), listOf("zone AE", "1%-a-year flood zone (high risk)", "Base flood elevation 9 ft"), listOf("911"))
            check(Say.water(listOf("100-year flood" to base, "forecast crest" to crest, "water now" to now, "record crest (2012)" to record)),
                listOf("100-year flood: about 4.5 ft at this spot (chest to shoulder-deep on an adult)", "forecast crest: dry here"), listOf("gauge stage"))
            check(Say.shelter("Hoboken HS", 0.34 * 1609.344, "northeast", 0.48 * 1609.344, false, false),
                listOf("0.34 mi away (straight line)", "0.48 mi by road", "not reported open by FEMA; call 211"))
            check(Say.route("Hoboken HS", 0.48 * 1609.344, 72.0, "drive", if (warning) 8 else 0, if (warning) 0 else 8, 0,
                if (warning) "Nearest by safe route under the active flood warning." else ""),
                listOf("0.48 mi by road", "about 1 min driving"), listOf("no flooded or flood-zone segments"))
        }
        check(Say.shelter("St. Peter & Paul Church", 0.46 * 1609.344, "east", 0.6 * 1609.344, false, false, null, "Red Cross Of Northern New Jersey", "Skipped 1 closer site in a FEMA flood zone."),
            listOf("run by Red Cross", "Skipped 1 closer site in a FEMA flood zone", "call 211"))
        check(Say.shelter("Hoboken HS", 549.0, "northeast", 772.0, false, true, "AE"), listOf("Warning: it is in FEMA flood zone AE"))
        assertEquals("true false false true", "${Say.urgent(true, 1.7, false)} ${Say.urgent(true, 0.5, false)} ${Say.urgent(false, 3.0, false)} ${Say.urgent(false, null, true)}")
        assertEquals("Chest to shoulder-deep", Depth.band(4.7))
        check(Say.gauge("New York Harbor at The Battery", 3.78, 6.9, "10:00 AM", 7.0, "No flooding"), listOf("gauge stage 3.8 ft now", "not the depth at your spot"))
    }

    @Test fun printfRoundingMatchesSwift() {
        assertEquals("0.1", fmt(0.15, 1))      // binary 0.1499999… : C printf rounds down
        assertEquals("4.5", fmt(4.49, 1))
        assertEquals("-0.0", fmt(-0.04, 1))
        assertEquals("9", fmt(9.0, 0))
        assertEquals("6 in", Depth.feet(0.49))
    }

    @Test fun hobokenEndToEnd() {
        val m = Pack.manifest()!!
        val pr = m.presets.first { it.id == "hoboken" }
        val region = m.regions.first { it.id == pr.region }
        val data = Pack.loadRegion(region)
        val gauges = Pack.decode<GaugeFile>("gauges.json")
        val pinned = GroundElev(pr.ground_1m!!, "USGS 1 m lidar (EPQS), pinned", false, null, "same value online and offline")
        val r = Flood.report(Pt(pr.lon, pr.lat), pr.name, data, gauges, pinned)
        assertEquals("AE", r.zone?.zone)
        val base = r.scenario(ScenarioKind.base)?.depthFt!!
        assertEquals(4.49, base, 0.01)
        check(Say.water(listOf("100-year flood" to base)), listOf("100-year flood: about 4.5 ft at this spot (chest to shoulder-deep on an adult)"))
        check(Say.zone(r.zone?.zone, r.zone?.subtype ?: "", r.bfe?.ft ?: r.zone?.bfe, emptyList(), false),
            listOf("You're in zone AE, the 1%-a-year flood zone (high risk). Base flood elevation 9 ft. No flood alert is active here."))
    }

    @Test fun otherDemoPlacesHaveDepths() {
        val m = Pack.manifest()!!
        for (pr in m.presets) {
            val data = Pack.loadRegion(m.regions.first { it.id == pr.region })
            val r = Flood.report(Pt(pr.lon, pr.lat), pr.name, data, null, GroundElev(pr.ground_1m!!, "pinned", false, null, ""))
            val d = r.scenario(ScenarioKind.base)?.depthFt
            println("${pr.id}: zone=${r.zone?.zone} bfe=${r.bfe?.ft} ground=${pr.ground_1m} depth100=${d?.let { fmt(it, 2) }} -> ${d?.let { Depth.phrase(it) }}")
            assertNotNull("${pr.id} has a zone", r.zone)
        }
    }

    @Test fun routeHobokenOffline() {
        val g = RoadGraph.load(listOf("c34017"))!!
        val m = Pack.manifest()!!
        val pr = m.presets.first { it.id == "hoboken" }
        val shelters = Pack.decode<ShelterFile>("shelters.json")!!.shelters
        val dest = shelters.minByOrNull { Geo.dist(Pt(pr.lon, pr.lat), it.pt) }!!
        val r = Router.plan(g, Pt(pr.lon, pr.lat), pr.name, dest.pt, dest.title, RouteMode.drive, FloodRules(), System.currentTimeMillis())!!
        println("route to ${dest.title}: ${r.summary} steps=${r.steps.size} waypoints=${r.handoffWaypoints.size} ms=${r.ms}")
        r.steps.forEach { println("  ${it.text} ${if (it.meters > 0) Geo.miles(it.meters) else ""}") }
        assertTrue(r.meters > 50)
        val blocked = FloodRules().apply { warningCounty = true }
        val r2 = Router.plan(g, Pt(pr.lon, pr.lat), pr.name, dest.pt, dest.title, RouteMode.drive, blocked, System.currentTimeMillis())!!
        println("under a warning: ${r2.summary}")
    }

    @Test fun classifierPicksTools() {
        assertEquals("my_zone", Assistant.classify("Am I in a flood zone?").name)
        assertEquals("water_height_at_me", Assistant.classify("How deep could it get here?").name)
        assertEquals("nearest_shelter", Assistant.classify("Where's the nearest shelter?").name)
        assertEquals("gauge_status", Assistant.classify("Is the river rising?").name)
        assertEquals("what_to_do", Assistant.classify("What should I do now?").name)
        val r = Assistant.classify("How do I get to the shelter safely?")
        assertEquals("route", r.name); assertEquals("nearest shelter", r.args["to"])
        val r2 = Assistant.classify("Directions to Hoboken Terminal")
        assertEquals("route", r2.name); assertEquals("hoboken terminal", r2.args["to"])
        assertEquals("trapped", Assistant.classify("I'm trapped in the attic").args["situation"])
    }
}
