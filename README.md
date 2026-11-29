# HighGround

**When the network goes down, the phones become the network. Powered by Firebase hybrid AI.**

HighGround is an emergency assistant for floods that keeps working with no signal. Every phone runs an AI agent for its
owner. The agents find each other directly, phone to phone, and answer each other's questions from what their owners
reported and from flood data saved on the phone before the storm.

Built for #BuildHybridAI. The full write-up with measurements is in [SUBMISSION.md](SUBMISSION.md); the presentation
video is in [`video/`](video/).

## Why it matters

A flood alert says water is coming. It does not say which shelter has what you need, which street is under water right
now, or what the people around you already know. That is when answers matter most, and it is also when the cell network
fails and cloud AI is out of reach.

## What it does

- **Agent mesh with no internet.** Phones link over Bluetooth and Wi-Fi. You tell your agent what you need or what you
  see; it asks the agents nearby and gives you one answer. iPhone and Android talk to each other.
- **Answers from saved data.** FEMA flood zones, ground heights, shelters and streets are saved on the phone, so "how
  deep could it get here?" and "get me to safety" work offline.
- **Is this deep?** Take a photo of the water; the model reads the waterline against things of known size.
- **Route check.** Before you walk, the AI checks the route against other phones' reports, FEMA zones, the NOAA
  forecast and the saved map.
- **Privacy.** Names, numbers and addresses are removed on the phone before anything is sent. No login.

## Firebase AI Logic at runtime (hybrid)

Every AI step is one typed call through the Firebase AI Logic SDK. With a connection it runs on Gemini in the cloud;
with no connection the same call runs on the model built into the phone.

| Platform | Where it is imported and called |
|---|---|
| iPhone (Swift) | `ios/FloodMap/Cloud.swift` (model setup), `ios/FloodMap/Mesh.swift` (agent steps), `ios/FloodMap/Assistant.swift` (Ask), `ios/FloodMap/AIFeatures.swift` (photo check, advice), `ios/FloodMap/RouteCheck.swift` (route check), `ios/FloodMap/FirebaseCheck.swift` (self-test) |
| Android (Kotlin) | `android/app/src/main/java/com/viabox/floodmap/Mesh.kt`, `Assistant.kt`, `FirebaseCheck.kt` |

Also used: Firebase Authentication (anonymous), Cloud Firestore, App Check, Remote Config, Hosting (data packs).

## Build and run

You need your own Firebase project with Firebase AI Logic (Gemini Developer API), Anonymous Authentication, Firestore
and App Check enabled. The client config files are not in this repository.

### iPhone

Needs a Mac with Xcode 27 and an iPhone on iOS 27 with Apple Intelligence on (for the on-device model).

1. Open `ios/FloodMap.xcodeproj` (generated from `ios/project.yml` with XcodeGen; packages resolve on first open).
2. Select the FloodMap target, set your signing team, and change the bundle id to your own.
3. Download your app's `GoogleService-Info.plist` from the Firebase console into `ios/FloodMap/`. Without it the app
   builds and runs on-device only.
4. Run on the phone. On first run Xcode's console prints an App Check debug token; register it in the Firebase console
   under App Check → Apps → Manage debug tokens.

Details: [ios/README.md](ios/README.md).

### Android

Needs JDK 21 and the Android SDK.

```sh
# put your app's google-services.json in android/app/ (without it the app builds device-only)
cd android
./gradlew :app:testDebugUnitTest :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

On first run logcat prints an App Check debug token; register it the same way. Details:
[android/README.md](android/README.md).

### Web

HighGround is a phone app: the mesh needs the phone's Bluetooth, Wi-Fi and on-device model. The site is one landing page
(`site/index.html`: the video and a link here), served with Firebase Hosting next to the data packs. The `web/` folder
holds an earlier browser version; it is not part of this submission.

### Data packs

The flood data pack for the demo counties ships in `ios/FloodMap/Resources/pack/` (Android reads the same files).
`tools/` rebuilds it from the public sources; the format is described in [docs/PACK_FORMAT.md](docs/PACK_FORMAT.md).

## What was measured, and what was not

Measured numbers (devices, dates, timings) are in [SUBMISSION.md](SUBMISSION.md). In short: the iPhone app runs fully
offline with the on-device model; iPhone and Android were linked over Wi-Fi and over Bluetooth alone on real phones.
Not done: Bluetooth between two Android phones, and an Android phone with an on-device model.

## Data sources

FEMA National Flood Hazard Layer, USGS 3DEP elevation and The National Map, NOAA / National Weather Service,
OpenStreetMap contributors (basemap via Protomaps). Estimates are for awareness, not an official forecast; follow
evacuation orders from local officials.

## License

Apache License 2.0, see [LICENSE](LICENSE).
