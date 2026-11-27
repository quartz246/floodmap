import Foundation
import FirebaseCore
import FirebaseAppCheck
import FirebaseAuth
import FirebaseAILogic
import FirebaseFirestore

/// Firebase wiring. Without GoogleService-Info.plist the app runs device-only (Apple's on-device model),
/// which is exactly the disaster case: no network, no cloud, everything still works.
enum Cloud {
    nonisolated(unsafe) static private(set) var enabled = false
    nonisolated(unsafe) static var modelName = "gemini-3.5-flash-lite"  // Remote Config "model_cloud" can change it

    static func configure() {
        guard Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil else {
            flog.notice("[Flood] cloud off: no GoogleService-Info.plist (device-only build)")
            return
        }
        // Firebase AI Logic requires App Check. Debug tokens are accepted for the hackathon build.
        AppCheck.setAppCheckProviderFactory(AppCheckDebugProviderFactory())
        FirebaseApp.configure()
        // Offline persistence: last-known alerts, gauge readings, shelter status, pack manifests and saved places.
        let fs = FirestoreSettings()
        fs.cacheSettings = PersistentCacheSettings(sizeBytes: 100 * 1024 * 1024 as NSNumber)
        Firestore.firestore().settings = fs
        enabled = true
        flog.notice("[Flood] cloud configured project=\(FirebaseApp.app()?.options.projectID ?? "?", privacy: .public) model=\(modelName, privacy: .public)")
        Task {
            let t0 = Date()
            do { _ = try await Auth.auth().signInAnonymously(); flog.notice("[Flood] anon auth ok in \(When.ms(since: t0)) ms") }
            catch { flog.error("[Flood] anon auth failed: \(String(reflecting: error), privacy: .public)") }
        }
        Task {
            let t0 = Date()
            do { let t = try await AppCheck.appCheck().token(forcingRefresh: false); flog.notice("[Flood] app check token ok in \(When.ms(since: t0)) ms, expires \(t.expirationDate, privacy: .public)") }
            catch { flog.error("[Flood] app check token failed: \(String(reflecting: error), privacy: .public)") }
        }
    }

    static var ai: FirebaseAI { FirebaseAI.firebaseAI(backend: .googleAI()) }
    static var gemini: GeminiLanguageModel { ai.geminiLanguageModel(name: modelName) }
}
