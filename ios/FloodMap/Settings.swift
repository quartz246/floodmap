import SwiftUI
import FirebaseAuth

// Settings: the account (optional), my location, what my agent may do.
//
// HighGround never needs an account: in a flood nobody should meet a sign-in wall, and with no connection there is
// nothing to sign in to. Every phone starts as an anonymous Firebase user. Creating an account links that same user
// to an email and password, so the saved places stay; signing out goes back to an anonymous user.

@MainActor
@Observable
final class Account {
    static let shared = Account()
    /// nil = no account (anonymous device user)
    var email: String?
    var busy = false
    var note: String?
    var error: String?
    @ObservationIgnored private var handle: AuthStateDidChangeListenerHandle?

    func listen() {
        guard Cloud.enabled, handle == nil else { return }
        handle = Auth.auth().addStateDidChangeListener { _, user in
            let mail = user?.isAnonymous == false ? user?.email : nil
            Task { @MainActor in Account.shared.email = mail }
        }
    }

    private func explain(_ e: Error) -> String {
        switch AuthErrorCode(rawValue: (e as NSError).code) {
        case .operationNotAllowed: return "Email sign-in is not switched on for this Firebase project yet."
        case .emailAlreadyInUse, .credentialAlreadyInUse: return "That email already has an account. Use Sign in."
        case .wrongPassword, .invalidCredential, .userNotFound: return "Email or password is not right."
        case .weakPassword: return "Use a password of at least 6 characters."
        case .invalidEmail: return "That does not look like an email address."
        case .networkError: return "No connection. An account needs one; everything else here does not."
        default: return e.localizedDescription
        }
    }

    func signUp(email: String, password: String) async {
        guard Cloud.enabled else { error = "Firebase is not configured in this build."; return }
        busy = true; error = nil; note = nil
        defer { busy = false }
        do {
            let cred = EmailAuthProvider.credential(withEmail: email, password: password)
            if let u = Auth.auth().currentUser, u.isAnonymous { _ = try await u.link(with: cred) }
            else { _ = try await Auth.auth().createUser(withEmail: email, password: password) }
            self.email = email; note = "Account created. Your saved places stay with it."
            flog.notice("[Flood] account sign-up ok linked_anonymous=true")
        } catch { self.error = explain(error); flog.error("[Flood] account sign-up failed: \((error as NSError).code)") }
    }

    func signIn(email: String, password: String) async {
        guard Cloud.enabled else { error = "Firebase is not configured in this build."; return }
        busy = true; error = nil; note = nil
        defer { busy = false }
        do {
            _ = try await Auth.auth().signIn(withEmail: email, password: password)
            self.email = email; note = "Signed in."
            flog.notice("[Flood] account sign-in ok")
        } catch { self.error = explain(error); flog.error("[Flood] account sign-in failed: \((error as NSError).code)") }
    }

    func signOut() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try Auth.auth().signOut()
            _ = try await Auth.auth().signInAnonymously()
            email = nil; note = "Signed out. The app keeps working without an account."
            flog.notice("[Flood] account sign-out ok, anonymous again")
        } catch { self.error = explain(error) }
    }
}

struct SettingsView: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var account = Account.shared
    @State private var mesh = Mesh.shared
    @State private var email = ""
    @State private var password = ""
    @State private var picking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Now", value: store.spotLabel)
                    Button { picking = true } label: { Label("Enter an address", systemImage: "magnifyingglass") }
                    Button { store.spot = .gps } label: { Label("Use where I am", systemImage: "location.fill") }
                } header: { Text("My location") } footer: {
                    Text("Flood depth, shelters and routes are worked out for this place. Other agents never get it: they see an area about half a mile wide.")
                }

                Section {
                    Toggle("Join the agent mesh", isOn: Bindable(mesh).on)
                    Toggle("My agent may answer others from my reports", isOn: Bindable(mesh).shareReports)
                    LabeledContent("My agent", value: mesh.myId)
                } header: { Text("My agent") } footer: {
                    Text("Phone to phone over Wi-Fi and Bluetooth, no internet needed. Your agent passes on what you report, never your name or address.")
                }

                Section {
                    if let mail = account.email {
                        LabeledContent("Signed in", value: mail)
                        Button("Sign out", role: .destructive) { Task { await account.signOut() } }.disabled(account.busy)
                    } else {
                        TextField("Email", text: $email).textContentType(.username).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password (6 characters or more)", text: $password).textContentType(.password)
                        HStack {
                            Button("Create account") { Task { await account.signUp(email: email.trimmingCharacters(in: .whitespaces), password: password) } }
                                .buttonStyle(.borderedProminent)
                            Button("Sign in") { Task { await account.signIn(email: email.trimmingCharacters(in: .whitespaces), password: password) } }
                                .buttonStyle(.bordered)
                        }
                        .disabled(account.busy || email.isEmpty || password.count < 6)
                    }
                    if let e = account.error { Text(e).font(.footnote).foregroundStyle(.orange) }
                    if let n = account.note { Text(n).font(.footnote).foregroundStyle(.green) }
                } header: { Text("Account (optional)") } footer: {
                    Text("You never need an account to use HighGround, and nothing here waits for one. An account keeps your saved places if you change phones.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $picking) { PlacePicker(store: store) }
        }
        .task { account.listen() }
    }
}
