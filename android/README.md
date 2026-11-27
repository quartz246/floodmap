# Flood Map for Android

Same app as the iPhone (`ios/`), same data, same sentences: offline-first FEMA flood zones, ground elevation,
water-vs-person depth, NOAA/NWS live feeds, flood-avoiding routes and a hybrid assistant. Kotlin + Jetpack Compose,
minSdk 26, targetSdk 37, MapLibre Native with the Protomaps OSM basemap from local PMTiles.

The APK ships the iPhone's `ios/FloodMap/Resources/pack` and `basemap` folders as assets (Gradle points at them,
nothing is copied into `android/`), so both apps read identical bytes. Everything works in airplane mode.

## Build (Linux, no Android Studio)

```sh
# JDK 21 and the Android SDK (cmdline-tools, platform 37.2, build-tools) under ~/android-sdk
export JAVA_HOME=~/jdk/jdk-21.0.13.1+2 ANDROID_HOME=~/android-sdk
# Firebase client config (gitignored; never commit it). Without it the app builds device-only (no cloud).
~/.local/bin/firebase apps:sdkconfig ANDROID 1:60686610782:android:6bbc5bde1e9dd7e220dfcf \
    --project floodmap-ig67b1 --out android/app/google-services.json
cd android
systemd-run --user --scope -p MemoryMax=12G ./gradlew :app:testDebugUnitTest :app:assembleDebug
# -> android/app/build/outputs/apk/debug/app-debug.apk
```

Unit tests (`app/src/test`) run the iPhone's Say checks and the Hoboken demo place end to end on the real pack files
(100-year flood 4.5 ft = chest to shoulder-deep; offline route to Hoboken HS 0.48 mi with 8 flood-zone segments).

## Install on the phone

**With adb (Mac Claude):**

1. On the phone: Settings → About phone → tap *Build number* 7 times → Developer options → turn on *USB debugging*.
2. Plug in the phone, accept the "Allow USB debugging?" prompt, then:

```sh
adb devices                                   # the phone must show as "device"
adb install -r app-debug.apk                  # -r replaces an older install
adb shell am start -n com.viabox.floodmap/.MainActivity
```

**Sideload without a computer:** copy `app-debug.apk` to the phone (Drive, USB, e-mail), open it in Files, allow
"Install unknown apps" for that app when asked, tap Install. Play Protect may warn about an unknown developer
(debug-signed build): tap *More details → Install anyway*.

First launch copies the offline basemap (64 MB) into app storage, about a second. Allow location, or pick a demo place.

## Hands-free launch extras (mirror the iPhone's FLOOD_DEMO_* flags)

```sh
A="adb shell am start -S -n com.viabox.floodmap/.MainActivity"
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_TAB here                      # Here screen, Hoboken
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_SCROLL person                  # scroll to the water-vs-person figure
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_SCENARIO record                # 100yr | forecast | now | record
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_ROUTE 1                        # Map: safe route to the nearest shelter
$A --es FLOOD_DEMO_PLACE manville --es FLOOD_DEMO_ROUTE_TO "Hoboken Terminal" --es FLOOD_DEMO_ROUTE_FROM hoboken
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_TAB map --es FLOOD_DEMO_ZOOM 15
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_ASK "Am I in a flood zone?"
$A --es FLOOD_DEMO_PLACE hoboken --es FLOOD_DEMO_ASKS "Am I in a flood zone?|How deep could it get here?|Where's the nearest shelter?"
```

| Extra | Values |
|---|---|
| `FLOOD_DEMO_PLACE` | `hoboken`, `eastwick`, `manayunk`, `manville`, `oceancity` (demo places with pinned USGS 1 m ground) |
| `FLOOD_DEMO_TAB` | `here`, `map`, `ask`, `live` |
| `FLOOD_DEMO_ROUTE` | `1` = route to the nearest shelter (flood-avoiding) |
| `FLOOD_DEMO_ROUTE_TO` / `_FROM` / `_MODE` | place, street, address, POI, `lat,lon`; mode `drive` / `walk` |
| `FLOOD_DEMO_ASK` / `FLOOD_DEMO_ASKS` | one question / several separated by `\|` |
| `FLOOD_DEMO_ASKMODE` | `auto` (default), `device`, `cloud` |
| `FLOOD_DEMO_ZOOM` | map zoom, e.g. `15` |
| `FLOOD_DEMO_SCENARIO` | `100yr`, `forecast`, `now`, `record` |
| `FLOOD_DEMO_SCROLL` | `person` |
| `FLOOD_DEMO_REFRESH` / `FLOOD_DEMO_SPEAK` | `1` = refresh live feeds / speak answers |

`-S` force-stops first so the extras apply to a fresh start (without it the running app gets them via `onNewIntent`).

**Logs:** every step prints one `[Flood] …` line, same text as the iPhone:

```sh
adb logcat -c; adb logcat -s Flood:I DebugAppCheckProvider:D
```

**Airplane mode test:** `adb shell cmd connectivity airplane-mode enable` (then `disable`). The yellow OFFLINE banner
shows the data ages; Here, Map (basemap + saved zones), routing and Ask all keep working.

## Assistant: hybrid on-device / cloud (Firebase AI Logic)

| Situation | Who answers | Badge |
|---|---|---|
| Online, Firebase configured | `gemini-3.5-flash-lite` (Remote Config `model_cloud`) via Firebase AI Logic, function calling over the 6 tools | CLOUD |
| Offline, phone has Gemini Nano (AICore) | Gemini Nano through Firebase AI Logic on-device mode (`firebase-ai-ondevice`, `InferenceMode.ONLY_ON_DEVICE`); the keyword router picks the tool, Nano phrases from its sentence | ON DEVICE · GEMINI NANO |
| Offline, no on-device model (most phones, including the owner's) | Keyword/rule router over the 6 tools (`my_zone`, `water_height_at_me`, `nearest_shelter`, `route`, `gauge_status`, `what_to_do`), code-built sentences from `Say.kt` | ON DEVICE (no AI model on this phone) |

Every tool returns the same ready sentence as the iPhone (`Say.kt` is a word-for-word port of `Say.swift`, with
C-printf rounding), so numbers never differ between phones or between cloud and device.

## Firebase console steps (project `floodmap-ig67b1`)

The Android app is registered: `1:60686610782:android:6bbc5bde1e9dd7e220dfcf`, package `com.viabox.floodmap`.

1. **App Check debug token (needed for cloud answers if AI Logic enforcement is on):** run the app once online, then
   `adb logcat -s DebugAppCheckProvider` prints `Enter this debug secret into the allow list in the Firebase Console…: <token>`.
   Console → App Check → Apps → *Flood Map Android* → ⋮ → *Manage debug tokens* → *Add debug token* → paste. The token
   is per install: a reinstall after "clear data" prints a new one.
2. **Play Integrity (later, for a Play Store build):** needs the app in Play Console and the signing key's SHA-256 under
   Project settings → Your apps → Android. Not done for this hackathon build (debug provider only).
3. Firestore rules (`users/{uid}/places`), Remote Config and AI Logic are already set up for the iPhone; Android uses
   the same ones (anonymous auth).

## What is where

| File | What |
|---|---|
| `Say.kt`, `Flood.kt` | Say sentences, depth bands, FEMA BFE rule, scenarios (ports of the Swift files) |
| `Pack.kt` | Pack loading (APK assets + downloaded county packs), hosted pack download with sha256 check |
| `Router.kt` | Road graph (`roads_*.bin`), A* with the same flood penalties, shelters ranking, Google Maps hand-off, offline search |
| `Live.kt` | NWS alerts, NWPS gauges, CO-OPS tides, FEMA open shelters, NOAA national layers, USGS EPQS, US Census geocoder; cached with "as of" |
| `Store.kt`, `Cloud.kt` | App state, network/GPS, Firebase (App Check debug, anonymous auth, Firestore offline cache, Remote Config), saved places |
| `Assistant.kt` | Hybrid assistant, tool router, Firebase AI Logic cloud + on-device |
| `Basemap.kt`, `MapScreen.kt` | MapLibre style from the Protomaps layers + PMTiles + flood overlays (pack zones offline, FEMA NFHL tiles online at z≥11) |
| `HereScreen.kt`, `WaterFigure.kt`, `AskScreen.kt`, `RouteSheet.kt`, `LiveScreen.kt` | Screens |

Attribution shown on the map: "© OpenStreetMap contributors · Protomaps · FEMA NFHL". No tile.openstreetmap.org, no
Google Places, no Nominatim; online address lookup uses the free US Census geocoder only for typed street addresses.

## Screenshots (JVM-rendered, not a device)

`docs/screenshots/` are the real Compose screens rendered by `ScreenshotTest` (Robolectric native graphics +
Roborazzi) with the real pack data and the network reported down (OFFLINE). They are not from a phone or an
emulator (this build box has no KVM access), and the MapLibre map cannot render there. Regenerate with
`./gradlew :app:testDebugUnitTest --tests '*ScreenshotTest*'` (writes `app/build/screenshots/`).
