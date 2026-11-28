package com.viabox.floodmap

import android.Manifest
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Accessibility
import androidx.compose.material.icons.filled.Map
import androidx.compose.material.icons.filled.Forum
import androidx.compose.material.icons.filled.Hub
import androidx.compose.material.icons.filled.SettingsInputAntenna
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material.icons.filled.WifiOff
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import java.time.Instant

val CardBg = Color(0xFF1C1C1E)
val Warn = Color(0xFFFF4539)
val Accent = Color(0xFF0A84FF)

class MainActivity : ComponentActivity() {
    private val askLocation = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { r ->
        Store.locationResult(r.values.any { it })
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        Store.start()
        // Ask for location once unless a demo place is being forced (hands-free tests must not stop on a dialog).
        val demo = intent?.extras?.keySet()?.any { it.startsWith("FLOOD_DEMO_") } == true
        if (!Store.hasLocationPermission && !demo && !getSharedPreferences("floodmap", MODE_PRIVATE).getBoolean("askedLocation", false)) {
            getSharedPreferences("floodmap", MODE_PRIVATE).edit().putBoolean("askedLocation", true).apply()
            askLocation.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
        }
        if (getSharedPreferences("floodmap", MODE_PRIVATE).getBoolean("mesh.on", false)) Mesh.start(applicationContext)
        Demo.run(intent)
        setContent {
            MaterialTheme(colorScheme = darkColorScheme(primary = Accent, background = Color.Black, surface = Color.Black)) {
                Root(requestLocation = { askLocation.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)) })
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        Demo.run(intent)
    }

    override fun onResume() {
        super.onResume()
        if (Store.online) Live.refreshAll(Store, "foreground")
    }
}

@Composable
fun Root(requestLocation: () -> Unit) {
    LaunchedEffect(Unit) {
        // Keep live data fresh while the app is open and online: every 10 minutes.
        while (true) { delay(600_000); if (Store.online) Live.refreshAll(Store, "timer") }
    }
    LaunchedEffect(UI.tab) { flog.notice("[Flood] tab ${listOf("here", "map", "ask", "live", "agents")[UI.tab]}") }
    Column(Modifier.fillMaxSize().background(Color.Black).safeDrawingPadding()) {
        StatusBanner()
        Box(Modifier.weight(1f)) {
            when (UI.tab) {
                0 -> HereScreen(requestLocation)
                1 -> MapScreen()
                2 -> AskScreen()
                3 -> LiveScreen()
                else -> AgentsScreen(requestLocation)
            }
        }
        NavigationBar(containerColor = Color(0xFF111111)) {
            val items = listOf(Triple("Here", Icons.Filled.Accessibility, 0), Triple("Map", Icons.Filled.Map, 1),
                Triple("Ask", Icons.Filled.Forum, 2), Triple("Live", Icons.Filled.SettingsInputAntenna, 3), Triple("Agents", Icons.Filled.Hub, 4))
            for ((label, icon, i) in items) {
                NavigationBarItem(selected = UI.tab == i, onClick = { UI.tab = i }, icon = { Icon(icon, label) }, label = { Text(label) },
                    colors = NavigationBarItemDefaults.colors(selectedIconColor = Color.White, indicatorColor = Accent))
            }
        }
    }
    if (UI.picking) PlacePicker(onDismiss = { UI.picking = false }, requestLocation = requestLocation)
    if (UI.directions) RouteSheet(onDismiss = { UI.directions = false })
}

// MARK: - OFFLINE / ONLINE banner with data ages

@Composable
fun StatusBanner() {
    var now by remember { mutableStateOf(Instant.now()) }
    LaunchedEffect(Unit) { while (true) { delay(30_000); now = Instant.now() } }
    val online = Store.online
    val fg = if (online) Color.White else Color.Black
    Row(Modifier.fillMaxWidth().background(if (online) Color(0xFF292929) else Color(0xFFFFD60A)).padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(if (online) Icons.Filled.Wifi else Icons.Filled.WifiOff, null, tint = fg)
        Column(Modifier.weight(1f)) {
            Text(if (online) "ONLINE" else "OFFLINE", color = fg, fontWeight = FontWeight.Black, fontSize = 17.sp)
            val d = Store.feedsAsOf
            val sub = if (d == null) "No live data yet" else "${if (online) "Data" else "Working from data saved on this phone"} · as of ${When.short(d)} (${When.age(d, now)})"
            Text(sub, color = fg, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (Store.isSimulated) Text("SIMULATED\nLOCATION", color = fg, fontSize = 10.sp, fontWeight = FontWeight.Black, textAlign = TextAlign.End, lineHeight = 11.sp)
    }
}
