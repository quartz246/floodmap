package com.viabox.floodmap

import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList

/** The agents over a real TCP connection on this machine, with no model and no network (the "Rules" engine).
 *  The other agent here is a bare socket that speaks the iPhone app's frames, so the bytes are checked too. */
class MeshTest {
    @After fun done() { Mesh.reset() }

    /** A second agent as raw frames: 4-byte length + payload; first frame 0x01 + id; then MeshMsg JSON. */
    class Peer(val id: String, port: Int) {
        val s = Socket(InetAddress.getLoopbackAddress(), port)
        val out = DataOutputStream(s.getOutputStream()); val inp = DataInputStream(s.getInputStream())
        val got = CopyOnWriteArrayList<MeshMsg>()
        @Volatile var helloFrom: String? = null
        init {
            frame(byteArrayOf(1) + id.toByteArray())
            Thread {
                try { while (true) { val n = inp.readInt(); val b = ByteArray(n); inp.readFully(b)
                    if (b[0].toInt() == 1) helloFrom = String(b, 1, n - 1) else got.add(JSON.decodeFromString(MeshMsg.serializer(), String(b))) } } catch (_: Exception) {}
            }.apply { isDaemon = true }.start()
        }
        fun frame(b: ByteArray) { synchronized(out) { out.writeInt(b.size); out.write(b); out.flush() } }
        fun send(json: String) = frame(json.toByteArray())
    }
    private fun waitFor(ms: Long = 5000, f: () -> Boolean) { val t = System.currentTimeMillis(); while (!f() && System.currentTimeMillis() - t < ms) Thread.sleep(20); assertTrue("timed out", f()) }

    @Test fun privacy_patterns() {
        val c = PrivacyGuard.scrub("This is Maria Lopez, call 201-555-0142. I need to charge my phone at 12 Garden St.")
        assertFalse(c.text.contains("Maria")); assertFalse(c.text.contains("555")); assertFalse(c.text.contains("Garden"))
        assertTrue(c.removed.containsAll(listOf("name", "phone number", "address")))
        assertEquals("I need to charge my phone, the power is out here.", PrivacyGuard.scrub("I need to charge my phone, the power is out here.").text)
    }

    @Test fun need_goes_out_answers_come_back_agent_sums_up() = runBlocking {
        Mesh.settleSec = 0.6
        Mesh.start(null)
        val peer = Peer("N-TEST", Mesh.link!!.port)
        waitFor { Mesh.peers == listOf("N-TEST") && peer.helloFrom == Mesh.myId }
        Mesh.ask("I need to charge my phone, the power is out here.")
        waitFor { peer.got.any { it.kind == "need" } }
        val need = peer.got.first { it.kind == "need" }
        assertEquals("power", need.need!!.category)
        assertEquals(4, need.ttl); assertEquals(0, need.hops)
        // the reply exactly as the iPhone's JSONEncoder writes one (absent optionals are left out)
        peer.send("""{"id":"A1","kind":"agent","tag":"know","from":"N-TEST","ttl":4,"hops":0,"at":1795000000.5,"replyTo":"${need.id}","text":"The library on Main is open and has power for charging."}""")
        waitFor { Mesh.cards.any { it.id == need.id } }
        val card = Mesh.cards.first { it.id == need.id }
        assertEquals("What 1 agent knows", card.title)
        assertTrue(card.detail.contains("library"))
        // a message seen twice is dropped
        val lines = Mesh.log.size
        peer.send("""{"id":"A1","kind":"agent","tag":"know","from":"N-TEST","ttl":4,"hops":0,"at":1795000000.5,"replyTo":"${need.id}","text":"again"}""")
        Thread.sleep(300); assertEquals(lines, Mesh.log.size)
    }

    @Test fun my_agent_answers_from_my_reports_only_when_allowed_and_carries_an_sos() = runBlocking {
        Mesh.start(null)
        val peer = Peer("N-TEST", Mesh.link!!.port)
        waitFor { Mesh.peers.isNotEmpty() }
        Mesh.post("The community center has power, people are charging phones there.")
        Mesh.post("Water is knee deep on River Road.")
        waitFor { peer.got.count { it.kind == "post" } == 2 }
        fun need(id: String, cat: String, item: String, sum: String) =
            """{"id":"$id","kind":"need","from":"N-TEST","ttl":4,"hops":0,"at":1795000000,"need":{"category":"$cat","item":"$item","urgency":"today","summary":"$sum"},"lat":40.74,"lon":-74.03}"""
        peer.send(need("Q1", "power", "phone charging", "Needs to charge a phone, power is out."))
        waitFor { peer.got.any { it.tag == "know" && it.replyTo == "Q1" } }
        assertTrue(peer.got.first { it.tag == "know" }.text!!.contains("community center"))
        // nothing that helps: no answer
        peer.send(need("Q2", "medical", "asthma inhaler", "A child needs an asthma inhaler."))
        // owner switched answering off: no answer either
        Mesh.setShare(null, false)
        peer.send(need("Q3", "power", "phone charging", "Needs to charge a phone."))
        // an SOS is acknowledged and carried, never answered with a guess
        peer.send(need("Q4", "rescue", "rescue", "Car stuck in rising water."))
        waitFor { peer.got.any { it.tag == "ack" && it.replyTo == "Q4" && it.to == "N-TEST" } }
        Thread.sleep(300)
        assertFalse(peer.got.any { it.replyTo == "Q2" || it.replyTo == "Q3" })
        Mesh.setShare(null, true)
    }
}
