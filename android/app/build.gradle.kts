plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

// google-services.json is gitignored (see README). Without it the app builds device-only: no cloud, everything
// else (packs, map, routing, the code-built assistant answers) still works.
val hasGoogleServices = file("google-services.json").exists()
if (hasGoogleServices) apply(plugin = "com.google.gms.google-services")

android {
    namespace = "com.viabox.floodmap"
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }

    defaultConfig {
        applicationId = "com.viabox.floodmap"
        minSdk = 26
        targetSdk = 37
        versionCode = 1
        versionName = "1.0-hackathon"
        buildConfigField("boolean", "HAS_FIREBASE", hasGoogleServices.toString())
        // Phones (arm64 / older 32-bit ARM) and the x86_64 emulator; 32-bit x86 dropped to save 13 MB.
        ndk { abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64") }
    }

    buildTypes {
        debug { isMinifyEnabled = false }
        release { isMinifyEnabled = false }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // Same data as the iPhone app: the iOS bundle's pack + basemap folders are the Android assets.
    sourceSets["main"].assets.directories.add("../../ios/FloodMap/Resources")

    androidResources {
        // MapLibre reads PMTiles from the APK with random access: keep them stored, not deflated.
        noCompress += listOf("pmtiles")
        // The iPhone's census outline layers are not used on Android (the OSM basemap replaces them).
        ignoreAssetsPattern = "!outline_*:!.*:!*~"
    }

    packaging {
        resources.excludes += listOf("META-INF/*.kotlin_module", "META-INF/DEPENDENCIES", "META-INF/LICENSE*", "META-INF/NOTICE*")
    }
    testOptions {
        unitTests.isReturnDefaultValues = true
        unitTests.isIncludeAndroidResources = true
        unitTests.all { it.systemProperty("roborazzi.test.record", "true"); it.maxHeapSize = "4g" }
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2026.11.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.core:core-ktx:1.19.1")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.11.0")

    implementation("org.maplibre.gl:android-sdk:13.8.0")

    implementation(platform("com.google.firebase:firebase-bom:35.2.0"))
    implementation("com.google.firebase:firebase-ai")
    implementation("com.google.firebase:firebase-ai-ondevice:16.0.0-beta08")
    implementation("com.google.firebase:firebase-appcheck-debug")
    implementation("com.google.firebase:firebase-auth")
    implementation("com.google.firebase:firebase-firestore")
    implementation("com.google.firebase:firebase-config")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20250517")
    // JVM screenshots of the real Compose screens (Robolectric native graphics + Roborazzi); no emulator needed.
    testImplementation("org.robolectric:robolectric:4.18.1")
    testImplementation("io.github.takahirom.roborazzi:roborazzi:1.79.0")
    testImplementation("io.github.takahirom.roborazzi:roborazzi-compose:1.79.0")
    testImplementation("androidx.compose.ui:ui-test-junit4")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
}

kotlin {
    compilerOptions {
        optIn.add("com.google.firebase.ai.type.PublicPreviewAPI")
    }
}
