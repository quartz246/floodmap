package com.viabox.floodmap

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import androidx.core.content.ContextCompat
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

// Third link: Bluetooth LE, no Wi-Fi needed. It speaks the iPhone app's BLELink (ios Mesh.swift) byte for byte:
// one GATT service, RX characteristic (the central writes frames), TX characteristic (the peripheral notifies frames).
// Frames: 4-byte big-endian length + payload, cut into pieces that fit the link. First frame: 0x01 + the mesh id.
// This phone takes the central role: it scans for the service, connects, and talks. The iPhone is both roles, so the
// two find each other; two Android phones need the same Wi-Fi link instead (no peripheral role here yet).
@SuppressLint("MissingPermission")
class BleLink(private val ctx: Context, val name: String, private val log: (String) -> Unit = {}) {
    var onPeers: (List<String>) -> Unit = {}
    var onData: (ByteArray, String) -> Unit = { _, _ -> }
    private val t0 = System.currentTimeMillis()
    private val adapter: BluetoothAdapter? = (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
    @Volatile private var running = false

    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private class Out(val dev: BluetoothDevice, val label: String) {
        var gatt: BluetoothGatt? = null
        var rx: BluetoothGattCharacteristic? = null
        @Volatile var name: String? = null
        @Volatile var ready = false
        var mtu = 23
        var inbuf = ByteArrayOutputStream()
        val queue = ArrayDeque<ByteArray>()
        var writing = false
    }
    private val outs = ConcurrentHashMap<String, Out>()

    val readyNames: List<String> get() = outs.values.filter { it.ready }.mapNotNull { it.name }.distinct().sorted()

    companion object {
        val SERVICE: UUID = UUID.fromString("8C5D0001-6F2A-4B1E-9D3C-48474D455348")
        val RX: UUID = UUID.fromString("8C5D0002-6F2A-4B1E-9D3C-48474D455348")
        val TX: UUID = UUID.fromString("8C5D0003-6F2A-4B1E-9D3C-48474D455348")
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        /** The permissions this link needs on this Android version (asked once, when the owner turns the agent on). */
        val permissions: Array<String>
            get() = if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
                    else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)

        fun allowed(ctx: Context) = permissions.all { ContextCompat.checkSelfPermission(ctx, it) == PackageManager.PERMISSION_GRANTED }

        fun framed(payload: ByteArray): ByteArray {
            val n = payload.size
            return byteArrayOf((n ushr 24).toByte(), (n ushr 16).toByte(), (n ushr 8).toByte(), n.toByte()) + payload
        }

        /** Whole frames out of a receive buffer; what is left stays in `buf`. A bad length empties it (as on the iPhone). */
        fun frames(buf: ByteArrayOutputStream): List<ByteArray> {
            var b = buf.toByteArray()
            val out = ArrayList<ByteArray>()
            while (b.size >= 4) {
                val n = ((b[0].toInt() and 255) shl 24) or ((b[1].toInt() and 255) shl 16) or ((b[2].toInt() and 255) shl 8) or (b[3].toInt() and 255)
                if (n <= 0 || n >= 200_000) { b = ByteArray(0); break }
                if (b.size < 4 + n) break
                out.add(b.copyOfRange(4, 4 + n))
                b = b.copyOfRange(4 + n, b.size)
            }
            buf.reset(); buf.write(b)
            return out
        }
    }

    private val scanCb = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, r: ScanResult) {
            val d = r.device
            if (!running || outs.containsKey(d.address)) return
            val label = r.scanRecord?.deviceName ?: "?"
            log("ble found device name=$label rssi=${r.rssi} t=${When.ms(t0)} ms")
            val o = Out(d, label); outs[d.address] = o
            o.gatt = d.connectGatt(ctx, false, gattCb, BluetoothDevice.TRANSPORT_LE)
        }
        override fun onScanFailed(errorCode: Int) { log("ble scan FAILED code=$errorCode") }
    }

    fun start() {
        if (running) return
        val a = adapter
        if (a == null) { log("ble link: this phone has no Bluetooth"); return }
        if (!allowed(ctx)) { log("ble link: not allowed yet (Nearby devices permission)"); return }
        if (!a.isEnabled) { log("ble link: Bluetooth is off"); return }
        val scanner = a.bluetoothLeScanner
        if (scanner == null) { log("ble link: no scanner"); return }
        running = true
        try {
            scanner.startScan(listOf(ScanFilter.Builder().setServiceUuid(ParcelUuid(SERVICE)).build()),
                ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), scanCb)
            log("ble link starting as $name, scanning")
        } catch (e: Exception) { running = false; log("ble scan could not start: ${e.javaClass.simpleName} ${e.message}") }
    }

    fun stop() {
        if (!running) return
        running = false
        try { adapter?.bluetoothLeScanner?.stopScan(scanCb) } catch (_: Exception) {}
        for (o in outs.values) try { o.gatt?.disconnect(); o.gatt?.close() } catch (_: Exception) {}
        outs.clear()
    }

    private val gattCb = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            val o = outs[g.device.address] ?: return
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                log("ble connected (as central) to=${o.label} status=$status t=${When.ms(t0)} ms")
                // Android's Bluetooth stack wants a short pause after the connect, and its calls made off the callback thread.
                // No MTU request from this side: measured Nov 29 against an iPhone and a Mac, the request never completed
                // and the link dropped. Apple devices ask for a bigger MTU themselves; onMtuChanged picks it up.
                main.postDelayed({ try { log("ble discover services ok=${g.discoverServices()}") } catch (e: Exception) { log("ble discover threw ${e.javaClass.simpleName}") } }, 400)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                log("ble disconnected (as central) from=${o.label} status=$status ready=${o.ready} t=${When.ms(t0)} ms")
                try { g.close() } catch (_: Exception) {}
                outs.remove(g.device.address)          // the scan is still on: it connects again when the device is back
                if (o.ready && running) onPeers(readyNames)
            }
        }
        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            outs[g.device.address]?.mtu = if (status == BluetoothGatt.GATT_SUCCESS) mtu else 23
            log("ble mtu=$mtu status=$status t=${When.ms(t0)} ms")
        }
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val o = outs[g.device.address] ?: return
            log("ble services found n=${g.services.size} status=$status t=${When.ms(t0)} ms")
            try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (_: Exception) {}
            val s = g.getService(SERVICE)
            val tx = s?.getCharacteristic(TX); val rx = s?.getCharacteristic(RX)
            if (tx == null || rx == null) { log("ble device has no mesh service, dropped"); g.disconnect(); return }
            o.rx = rx
            g.setCharacteristicNotification(tx, true)
            val d = tx.getDescriptor(CCCD)
            if (d == null) { log("ble no notify descriptor, dropped"); g.disconnect(); return }
            if (Build.VERSION.SDK_INT >= 33) log("ble subscribe asked rc=${g.writeDescriptor(d, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)}")
            else { @Suppress("DEPRECATION") d.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE; @Suppress("DEPRECATION") g.writeDescriptor(d) }
        }
        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
            val o = outs[g.device.address] ?: return
            if (status != BluetoothGatt.GATT_SUCCESS) { log("ble subscribe failed status=$status"); g.disconnect(); return }
            o.ready = true
            log("ble link ready (as central) write_max=${o.mtu - 3} t=${When.ms(t0)} ms")
            write(o, byteArrayOf(1) + name.toByteArray())
            if (o.name != null) onPeers(readyNames)      // the other side's greeting can arrive before this callback
        }
        override fun onServiceChanged(g: BluetoothGatt) {
            log("ble services changed on the other device, reconnecting")
            try { g.disconnect() } catch (_: Exception) {}
        }
        // Android 13+: the value comes as an argument. Older: it is read from the characteristic.
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray) { incoming(g, ch, value) }
        @Deprecated("Android 12 and older")
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION") incoming(g, ch, ch.value ?: return)
        }
        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            val o = outs[g.device.address] ?: return
            if (status != BluetoothGatt.GATT_SUCCESS) {
                // A lost piece would leave the other side with half a frame. Measured Nov 29: after the iPhone app restarted,
                // every write failed with status 1 (its characteristics had moved) while the radio link stayed up.
                // Drop the link; the scan finds the device again and starts clean.
                log("ble write failed status=$status, link dropped to start clean")
                synchronized(o) { o.writing = false; o.queue.clear() }
                try { g.disconnect() } catch (_: Exception) {}
                return
            }
            synchronized(o) { o.writing = false }
            pump(o)
        }
    }

    private fun incoming(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray) {
        if (ch.uuid != TX) return
        val o = outs[g.device.address] ?: return
        val fs = synchronized(o) { o.inbuf.write(value); frames(o.inbuf) }
        for (f in fs) {
            if (f[0].toInt() == 1) {
                o.name = String(f, 1, f.size - 1)
                log("ble peer named ${o.name} (we are central) t=${When.ms(t0)} ms")
                onPeers(readyNames)
            } else o.name?.let { onData(f, it) }
        }
    }

    private fun write(o: Out, payload: ByteArray) {
        val all = framed(payload); val step = maxOf(20, o.mtu - 3)
        synchronized(o) { var i = 0; while (i < all.size) { o.queue.addLast(all.copyOfRange(i, minOf(all.size, i + step))); i += step } }
        pump(o)
    }

    private fun pump(o: Out) {
        val g = o.gatt ?: return; val rx = o.rx ?: return
        val piece = synchronized(o) { if (o.writing || o.queue.isEmpty()) return; o.writing = true; o.queue.removeFirst() }
        val ok = try {
            if (Build.VERSION.SDK_INT >= 33) g.writeCharacteristic(rx, piece, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == 0
            else { @Suppress("DEPRECATION") rx.value = piece; rx.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT; @Suppress("DEPRECATION") g.writeCharacteristic(rx) }
        } catch (e: Exception) { false }
        if (!ok) { log("ble write not accepted, link dropped"); synchronized(o) { o.writing = false; o.queue.clear() }; try { g.disconnect() } catch (_: Exception) {} }
    }

    /** Send to every connected device except `except`. */
    fun send(data: ByteArray, except: String? = null) {
        for (o in outs.values) { val n = o.name ?: continue; if (o.ready && n != except) write(o, data) }
    }
}
