package com.viabox.floodmap

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import kotlinx.coroutines.launch
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

// Settings: my location, and what my agent may do. No account and no sign-in: every phone is an anonymous Firebase user.


@Composable
private fun Section(title: String, footer: String, content: @Composable () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(bottom = 18.dp)) {
        Text(title.uppercase(), color = Color(0xFF8E8E93), fontSize = 12.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(start = 4.dp, bottom = 6.dp))
        Column(Modifier.fillMaxWidth().background(CardBg, RoundedCornerShape(14.dp)).padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) { content() }
        Text(footer, color = Color(0xFF8E8E93), fontSize = 12.sp, modifier = Modifier.padding(start = 4.dp, top = 6.dp, end = 4.dp))
    }
}

@Composable
fun SettingsScreen(requestLocation: () -> Unit) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)) {
        Text("Settings", color = Color.White, fontSize = 28.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 14.dp))

        Section("My location", "Flood depth, shelters and routes are worked out for this place.") {
            Text(Store.spotLabel, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(onClick = { UI.picking = true }) { Text("Choose a place", color = Color.White) }
                OutlinedButton(onClick = { if (Store.hasLocationPermission) Store.chooseSpot(Spot.Gps) else requestLocation() }) { Text("Use where I am") }
            }
        }

        Section("Firebase on this phone", "Every Firebase product the app uses, called for real from this phone.") {
            Button(onClick = { App.scope.launch { FirebaseCheck.run() } }) { Text("Run the Firebase check", color = Color.White) }
            for (r in FirebaseCheck.rows) Text("${if (r.ok) "PASS" else "FAIL"} · ${r.name} · ${r.detail} · ${r.ms} ms", color = if (r.ok) Color(0xFF30D158) else Color(0xFFFF9F0A), fontSize = 13.sp)
        }

        Section("My agent", "Your agent only ever passes on what you reported, with names, numbers and addresses taken out. It never says where you are.") {
            val ctx = androidx.compose.ui.platform.LocalContext.current.applicationContext
            Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text("Talk to agents on phones nearby", color = Color.White, fontSize = 15.sp, modifier = Modifier.weight(1f))
                androidx.compose.material3.Switch(Mesh.on, { if (it) Mesh.start(ctx) else Mesh.stop(ctx) })
            }
            Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text("My agent may answer others from my reports", color = Color.White, fontSize = 15.sp, modifier = Modifier.weight(1f))
                androidx.compose.material3.Switch(Mesh.shareReports, { Mesh.setShare(ctx, it) })
            }
            Text("Agent id ${Mesh.myId} (random, not your name)", color = Color(0xFF8E8E93), fontSize = 13.sp)
        }
    }
}
