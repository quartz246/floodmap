package com.viabox.floodmap

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import kotlin.math.cos

/** tools/compare_inundation_routes.py on the bundled snapshot: per demo place, the 2 nearest shelters by drive, old
 *  rule (every FEMA SFHA edge blocked under the warning) vs the inundation rule, with the gauges in the pack. */
class InundationRouteTest {
    companion object {
        @BeforeClass @JvmStatic fun setup() {
            Pack.testDir = listOf(File("../../ios/FloodMap/Resources/pack"), File("../ios/FloodMap/Resources/pack")).first { it.exists() }
        }
        val RID = mapOf("manville" to "34035", "hoboken" to "34017", "oceancity" to "34009", "philadelphia" to "42101")
        val WARNED = setOf("34017", "34009", "42101")   // NWS coastal flood warnings at the 2026-11-27 snapshot
    }

    data class Row(val place: String, val shelter: String, val oldMi: Double, val oldMin: Double, val oldBlocked: Int,
                   val newMi: Double, val newMin: Double, val newBlocked: Int, val underwater: Int, val summary: String)

    private fun rows(): List<Row> {
        val m = Pack.manifest()!!
        val gf = Pack.decode<GaugeFile>("gauges.json")!!
        val gauges = gf.gauges
        // "now" pinned to the snapshot's fetch time, so the forecast crest (and the level) never drifts.
        val now = When.parse(gf.fetched)!!
        println("gauges snapshot fetched ${gf.fetched}")
        val shelters = Pack.decode<ShelterFile>("shelters.json")!!.shelters
        val out = ArrayList<Row>()
        val graphs = HashMap<String, RoadGraph>()
        for (pr in m.presets) {
            val fips = RID[pr.region]!!
            val g = graphs.getOrPut(fips) { RoadGraph.load(listOf("c$fips"))!! }
            val from = Pt(pr.lon, pr.lat)
            val k = cos(Math.toRadians(pr.lat))
            val near = shelters.sortedBy { (it.lat - pr.lat) * (it.lat - pr.lat) + ((it.lon - pr.lon) * k) * ((it.lon - pr.lon) * k) }.take(2)
            for (sh in near) {
                val old = FloodRules().apply { warningCounty = fips in WARNED }
                val new = FloodRules().apply { warningCounty = fips in WARNED }
                val note = Router.addInundation(new, g, from, gauges, now)
                val a = Router.plan(g, from, pr.name, sh.pt, sh.title, RouteMode.drive, old, System.currentTimeMillis())!!
                val b = Router.plan(g, from, pr.name, sh.pt, sh.title, RouteMode.drive, new, System.currentTimeMillis())!!.copy(inundNote = note)
                out.add(Row(pr.id, sh.title, a.meters / 1609.344, a.seconds / 60, a.blockedUsed, b.meters / 1609.344, b.seconds / 60, b.blockedUsed, b.underwaterUsed, b.summary))
            }
        }
        println("place      shelter                    | old: mi  min blocked | new: mi  min blocked underwater")
        for (r in out) println("%-10s %-26s | %5.2f %4.1f %3d     | %5.2f %4.1f %3d     %3d".format(r.place, r.shelter.take(26), r.oldMi, r.oldMin, r.oldBlocked, r.newMi, r.newMin, r.newBlocked, r.underwater))
        for (r in out) println("SAY ${r.place}: ${r.summary}")
        return out
    }

    @Test fun compareInundationRoutes() {
        val rows = rows()
        val hob = rows.first { it.place == "hoboken" && it.shelter.startsWith("St. Peter") }
        // Targets from the iPhone / tools/compare_inundation_routes.py, with the level pinned to the snapshot time.
        assertEquals(0.88, hob.newMi, 0.01); assertEquals(0, hob.underwater)
        assertEquals(2.21, rows.first { it.place == "eastwick" && it.shelter.startsWith("Colwyn") }.newMi, 0.02)
        assertEquals(1.46, rows.first { it.place == "manayunk" && it.shelter.startsWith("Belmont") }.newMi, 0.02)
        assertTrue(rows.isNotEmpty())
    }
}
