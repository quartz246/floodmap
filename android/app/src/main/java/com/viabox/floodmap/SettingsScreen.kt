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
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.google.firebase.FirebaseNetworkException
import com.google.firebase.auth.EmailAuthProvider
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseAuthException

// Settings: my location, and the account (optional).
//
// HighGround never needs an account: in a flood nobody should meet a sign-in wall, and with no connection there is
// nothing to sign in to. Every phone starts as an anonymous Firebase user. Creating an account links that same user
// to an email and password, so the saved places stay; signing out goes back to an anonymous user.

object Account {
    /** null = no account (anonymous device user) */
    var email by mutableStateOf<String?>(null); private set
    var busy by mutableStateOf(false); private set
    var note by mutableStateOf<String?>(null); private set
    var error by mutableStateOf<String?>(null); private set
    private var listening = false

    fun listen() {
        if (!Cloud.enabled || listening) return
        listening = true
        FirebaseAuth.getInstance().addAuthStateListener { a -> val u = a.currentUser; email = if (u != null && !u.isAnonymous) u.email else null }
    }

    fun explain(e: Exception): String = when {
        e is FirebaseNetworkException -> "No connection. An account needs one; everything else here does not."
        e is FirebaseAuthException -> when (e.errorCode) {
            "ERROR_OPERATION_NOT_ALLOWED" -> "Email sign-in is not switched on for this Firebase project yet."
            "ERROR_EMAIL_ALREADY_IN_USE", "ERROR_CREDENTIAL_ALREADY_IN_USE" -> "That email already has an account. Use Sign in."
            "ERROR_WRONG_PASSWORD", "ERROR_INVALID_CREDENTIAL", "ERROR_USER_NOT_FOUND" -> "Email or password is not right."
            "ERROR_WEAK_PASSWORD" -> "Use a password of at least 6 characters."
            "ERROR_INVALID_EMAIL" -> "That does not look like an email address."
            else -> e.message ?: "Could not do that."
        }
        else -> e.message ?: "Could not do that."
    }

    private fun begin(): Boolean {
        if (!Cloud.enabled) { error = "Firebase is not configured in this build."; return false }
        busy = true; error = null; note = null
        return true
    }

    /** New account: the anonymous user this phone already has becomes the account, so its saved places stay. */
    fun signUp(mail: String, password: String) {
        if (!begin()) return
        val auth = FirebaseAuth.getInstance()
        val u = auth.currentUser
        val task = if (u != null && u.isAnonymous) u.linkWithCredential(EmailAuthProvider.getCredential(mail, password))
                   else auth.createUserWithEmailAndPassword(mail, password)
        task.addOnSuccessListener { busy = false; email = mail; note = "Account created. Your saved places stay with it."; flog.notice("[Flood] account sign-up ok linked_anonymous=${u?.isAnonymous == true}") }
            .addOnFailureListener { busy = false; error = explain(it); flog.error("[Flood] account sign-up failed: ${(it as? FirebaseAuthException)?.errorCode ?: it.javaClass.simpleName}") }
    }

    fun signIn(mail: String, password: String) {
        if (!begin()) return
        FirebaseAuth.getInstance().signInWithEmailAndPassword(mail, password)
            .addOnSuccessListener { busy = false; email = mail; note = "Signed in."; flog.notice("[Flood] account sign-in ok"); CloudStore.listenPlaces() }
            .addOnFailureListener { busy = false; error = explain(it); flog.error("[Flood] account sign-in failed: ${(it as? FirebaseAuthException)?.errorCode ?: it.javaClass.simpleName}") }
    }

    /** Back to an anonymous user, so the app keeps working. */
    fun signOut() {
        if (!begin()) return
        val auth = FirebaseAuth.getInstance()
        auth.signOut()
        auth.signInAnonymously()
            .addOnSuccessListener { busy = false; email = null; note = "Signed out. The app keeps working without an account."; flog.notice("[Flood] account sign-out ok, anonymous again") }
            .addOnFailureListener { busy = false; error = explain(it) }
    }
}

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
    var mail by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    Account.listen()
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)) {
        Text("Settings", color = Color.White, fontSize = 28.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 14.dp))

        Section("My location", "Flood depth, shelters and routes are worked out for this place.") {
            Text(Store.spotLabel, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(onClick = { UI.picking = true }) { Text("Choose a place", color = Color.White) }
                OutlinedButton(onClick = { if (Store.hasLocationPermission) Store.chooseSpot(Spot.Gps) else requestLocation() }) { Text("Use where I am") }
            }
        }

        Section("Account (optional)", "You never need an account to use HighGround, and nothing here waits for one. An account keeps your saved places if you change phones.") {
            val signed = Account.email
            if (signed != null) {
                Text("Signed in", color = Color(0xFF8E8E93), fontSize = 13.sp)
                Text(signed, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
                TextButton(onClick = { Account.signOut() }, enabled = !Account.busy) { Text("Sign out", color = Warn) }
            } else {
                OutlinedTextField(mail, { mail = it.trim() }, label = { Text("Email") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email))
                OutlinedTextField(password, { password = it }, label = { Text("Password (6 characters or more)") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                    visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
                val ok = !Account.busy && mail.isNotEmpty() && password.length >= 6
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Button(onClick = { Account.signUp(mail, password) }, enabled = ok) { Text("Create account", color = if (ok) Color.White else Color.Gray) }
                    OutlinedButton(onClick = { Account.signIn(mail, password) }, enabled = ok) { Text("Sign in") }
                }
            }
            Account.error?.let { Text(it, color = Color(0xFFFF9F0A), fontSize = 13.sp) }
            Account.note?.let { Text(it, color = Color(0xFF30D158), fontSize = 13.sp) }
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
