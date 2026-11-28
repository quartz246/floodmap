package com.viabox.floodmap

import android.app.Application
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import com.github.takahirom.roborazzi.captureRoboImage
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.setMain
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File

class TestApp : Application()

/** Renders the real Compose screens on the JVM (no emulator: this box has no KVM access) with the real pack data.
 *  The network is reported as down, so these are the OFFLINE renderings. MapLibre (native GL) cannot render here. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi", application = TestApp::class)
class ScreenshotTest {
    @get:Rule val compose = createComposeRule()
    private val out = File("build/screenshots").apply { mkdirs() }

    @Before fun setup() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        val app = RuntimeEnvironment.getApplication()
        Pack.ctx = app; Store.ctx = app
        Pack.testDir = listOf(File("../../ios/FloodMap/Resources/pack"), File("../ios/FloodMap/Resources/pack")).first { it.exists() }
        Store.init(app)
        CloudStore.init()
        val pr = Store.presets.first { it.id == "hoboken" }
        Store.chooseSpot(Spot.PresetSpot(pr))
        val reg = Store.regions.first { it.id == pr.region }
        val d = Pack.loadRegion(reg)
        Store.regionData[reg.id] = d
        Store.loading.clear()
        Store.computeShelterZones(d)
        Store.refreshReport("test", force = true)
    }

    private fun screen(content: @androidx.compose.runtime.Composable () -> Unit) {
        compose.setContent {
            MaterialTheme(colorScheme = darkColorScheme(primary = Accent, background = Color.Black, surface = Color.Black)) {
                Column(Modifier.fillMaxSize().background(Color.Black)) { StatusBanner(); Column(Modifier.weight(1f)) { content() } }
            }
        }
        compose.waitForIdle()
    }

    @Test fun settings_offline() {
        screen { SettingsScreen {} }
        compose.onRoot().captureRoboImage(File(out, "6_settings_location_account.png").path)
    }

    /** A real exchange over a socket with a second agent (no model, no network), then the screen as the owner sees it. */
    @Test fun agents_offline_exchange() {
        Mesh.reset(); Mesh.settleSec = 0.5
        Mesh.start(null)
        val peer = MeshTest.Peer("N-7KQ2", Mesh.link!!.port)
        val sh = Store.nearestShelters(3).last().first
        runBlocking {
            while (Mesh.peers.isEmpty()) Thread.sleep(20)
            Mesh.ask("I need to charge my phone, the power is out here.")
            while (peer.got.none { it.kind == "need" }) Thread.sleep(20)
            val need = peer.got.first { it.kind == "need" }
            peer.send("""{"id":"S1","kind":"agent","tag":"know","from":"N-7KQ2","ttl":4,"hops":0,"at":1795000000,"replyTo":"${need.id}","text":"${sh.name} has power and people are charging phones there."}""")
            val t = System.currentTimeMillis()
            while (Mesh.cards.isEmpty() && System.currentTimeMillis() - t < 20000) Thread.sleep(50)
        }
        org.junit.Assert.assertTrue(Mesh.cards.first().title.startsWith("Go to"))
        screen { AgentsScreen {} }
        compose.onRoot().captureRoboImage(File(out, "7_agents_offline_exchange.png").path)
        Mesh.reset()
    }

    @Test fun here_hoboken() {
        screen { HereScreen {} }
        compose.onRoot().captureRoboImage(File(out, "1_here_hoboken_offline.png").path)
    }

    @Test fun here_hoboken_person() {
        UI.scrollPerson = true
        screen { HereScreen {} }
        compose.mainClock.advanceTimeBy(3000)
        compose.waitForIdle()
        compose.onRoot().captureRoboImage(File(out, "2_here_hoboken_water_vs_person.png").path)
    }

    @Test fun ask_offline_answers() {
        runBlocking {
            for (q in listOf("Am I in a flood zone?", "How deep could it get here?", "Where's the nearest shelter?")) AskModel.ask(q, AskMode.auto, false)
        }
        screen { AskScreen() }
        compose.onRoot().captureRoboImage(File(out, "3_ask_offline_answers.png").path)
        AskModel.lines.filter { !it.mine }.forEach { println("ANSWER [${it.source?.badge}] tools=${it.tools}: ${it.text}") }
    }

    @Test fun route_and_live_offline() {
        runBlocking { AskModel.ask("How do I get to the shelter safely?", AskMode.auto, false) }
        AskModel.lines.filter { !it.mine }.forEach { println("ANSWER [${it.source?.badge}] tools=${it.tools}: ${it.text}") }
        Router.current?.let { r -> println("ROUTE ${r.summary}"); r.steps.forEach { println("  ${it.text}") }; println("GOOGLE ${r.googleURL}") }
        screen { LiveScreen() }
        compose.onRoot().captureRoboImage(File(out, "4_live_offline_data_ages.png").path)
    }

    @Test fun ask_offline_route() {
        AskModel.lines.clear()
        runBlocking { AskModel.ask("How do I get to the shelter safely?", AskMode.auto, false) }
        AskModel.lines.filter { !it.mine }.forEach { println("ROUTE ANSWER [${it.source?.badge}]: ${it.text}") }
        screen { AskScreen() }
        compose.onRoot().captureRoboImage(File(out, "5_ask_offline_route_inundation.png").path)
    }
}
