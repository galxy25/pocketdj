plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.androidx.baselineprofile)
    alias(libs.plugins.ksp)
}

// Release signing inputs (release plan A1/A3): environment first, then Gradle properties
// (-P or ~/.gradle/gradle.properties). Nothing secret lives in git; without
// ANDROID_UPLOAD_STORE_FILE the release build is left unsigned (CI / other agents still build).
fun releaseInput(name: String): String? =
    System.getenv(name)?.takeIf { it.isNotBlank() }
        ?: project.findProperty(name)?.toString()?.takeIf { it.isNotBlank() }

// P2-SURF-12: the app module aggregates every @AppFunction into the generated app_functions*.xml the platform indexes.
ksp { arg("appfunctions:aggregateAppFunctions", "true") }

android {
    namespace = "com.levi.pocketdj"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.levi.pocketdj"
        minSdk = 35
        targetSdk = 36
        // Play + sideload share one monotonic sequence: a Unix timestamp passed as
        // -PversionCode=$(date +%s) (same scheme as BUILD_NUMBER in apple/scripts/testflight.sh).
        // Dev builds keep 1.
        versionCode = (project.findProperty("versionCode") ?: "1").toString().toInt()
        versionName = (project.findProperty("versionName") ?: "1.0.0").toString()

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // Diagnostics upload channel gate (decision D8): DEBUG || DIAG_CHANNEL.
        // Release builds stay false; a TestFlight-style internal channel flips it.
        buildConfigField("boolean", "DIAG_CHANNEL", "false")
        // Song recognizer: release always runs ShazamKit; debug uses a no-match stub unless built with
        // -PrealShazam=true (the stub hid a release-only Shazam 401, 2026-11).
        buildConfigField("boolean", "REAL_SHAZAM", (project.findProperty("realShazam") == "true").toString())
        // Build identity for Settings ▸ Debug (SVC-5); "unknown" outside a git checkout.
        // providers.exec (not ProcessBuilder): the configuration cache tracks its output, so a new
        // HEAD invalidates the cached configuration instead of baking in a stale sha.
        val gitSha = runCatching {
            providers.exec {
                commandLine("git", "rev-parse", "--short", "HEAD")
                workingDir = projectDir
                isIgnoreExitValue = true
            }.standardOutput.asText.get().trim()
        }.getOrNull()?.takeIf { it.matches(Regex("[0-9a-f]{4,40}")) } ?: "unknown"
        buildConfigField("String", "GIT_SHA", "\"$gitSha\"")

        // STU-2: Studio native DSP lib (cpp/pdjdsp). ABI filters live on the build types below:
        // build-type filters MERGE with defaultConfig's, so one here could never be narrowed.
        externalNativeBuild {
            cmake {
                cppFlags += "-std=c++17"
                // Play's 16 KB page-size rule: NDK r27 links 4 KB-aligned unless asked
                // (CMakeLists.txt also passes -z max-page-size=16384).
                arguments += listOf("-DANDROID_STL=c++_shared", "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON")
            }
        }
        // Q99: the diag-key import VIEW filters (incl. content:// */*) live on an activity-alias
        // that is enabled only in builds with the diag channel (debug, or -PdiagChannel=true).
        manifestPlaceholders["diagKeyImport"] = "false"
    }

    signingConfigs {
        create("release") {
            val store = releaseInput("ANDROID_UPLOAD_STORE_FILE")
            if (store != null) {
                storeFile = file(store)
                storePassword = releaseInput("ANDROID_UPLOAD_STORE_PASS")
                keyAlias = releaseInput("ANDROID_UPLOAD_KEY_ALIAS") ?: "upload"
                keyPassword = releaseInput("ANDROID_UPLOAD_KEY_PASS") ?: storePassword
                if (store.endsWith(".p12") || store.endsWith(".pfx")) storeType = "pkcs12"
            }
        }
    }

    ndkVersion = "27.2.12479018"
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/pdjdsp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    buildTypes {
        debug {
            // Real devices are arm64; x86_64 serves the emulator.
            ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
            manifestPlaceholders["diagKeyImport"] = "true"
        }
        release {
            // Play/sideload ship arm64-v8a only. The Apple Music SDK has no x86_64 (an x86_64 copy
            // would have no Apple Music), and its armeabi-v7a libappleMusicSDK.so + libc++_shared.so
            // are 4 KB-aligned (0x1000), so v7a stays out too (minSdk 35 devices are ~all arm64).
            // -PincludeX86=true adds x86_64 for the emulator smoke test of a minified build only.
            ndk {
                abiFilters += "arm64-v8a"
                if (project.findProperty("includeX86") == "true") abiFilters += "x86_64"
            }
            if (releaseInput("ANDROID_UPLOAD_STORE_FILE") != null) {
                signingConfig = signingConfigs.getByName("release")
            }
            // -PdiagChannel=true: internal diag-channel build (D8 / Q99).
            if (project.findProperty("diagChannel") == "true") {
                buildConfigField("boolean", "DIAG_CHANNEL", "true")
                manifestPlaceholders["diagKeyImport"] = "true"
            }
            // R8 full mode (AGP default) + optimized resource shrinking (AGP 9 default when
            // isShrinkResources) + proguard-android-optimize.txt. Play "R8 optimization" checklist.
            isMinifyEnabled = true
            isShrinkResources = true
            isDebuggable = false
            // AGP's VCS stamp needs .git in the Gradle ROOT project (android/); the git root is the
            // repo above it, so AGP 8 only ever wrote "NO_SUPPORTED_VCS_FOUND" and AGP 9 fails the
            // build. The commit is stamped as BuildConfig.GIT_SHA instead (Settings ▸ Debug).
            vcsInfo.include = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    // PocketDJ ships English UI only (res/values, no translations). Library translations (appcompat,
    // material, the musickitauth sign-in screens: ~50 locales) would otherwise make a mixed-language
    // UI and bloat resources.arsc. Add a locale here when the app itself is translated.
    androidResources {
        localeFilters += listOf("en")
    }

    // mediaplayback + shazamkit AARs both bundle libc++_shared.so (and the app builds its own).
    packaging { jniLibs { pickFirsts += "**/libc++_shared.so" } }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // AGP 9 built-in Kotlin: jvmTarget follows compileOptions.targetCompatibility (17).

    // MIX-2: instrumented audio tests share the JVM mp3 fixtures
    sourceSets.getByName("androidTest").resources.srcDir("src/test/resources")

    buildFeatures {
        compose = true
        buildConfig = true
        prefab = true // Oboe ships as a prefab AAR (STU-2)
    }
}

// Baseline + Startup Profiles (:baselineprofile generates them; see its build file). The generated
// profiles are committed under src/release/generated/baselineProfiles, so release builds never need
// a device. dexLayoutOptimization: R8 packs the startup-profile classes into the primary dex.
baselineProfile {
    automaticGenerationDuringBuild = false
    saveInSrc = true
    dexLayoutOptimization = true
}

dependencies {
    baselineProfile(project(":baselineprofile"))
    // Installs the bundled baseline profile on sideloaded APKs too (Play installs it itself).
    implementation(libs.androidx.profileinstaller)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.test.runner)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.activity.compose)

    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.ui)
    implementation(libs.androidx.ui.graphics)
    implementation(libs.androidx.ui.tooling.preview)
    implementation(libs.androidx.material3)
    implementation(libs.androidx.material.icons.extended)
    implementation(libs.androidx.navigation.compose)

    // Declared for Phase 1+ use (network + serialization + image loading).
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.okhttp)
    implementation(libs.coil.compose)

    // Playback: Media3/ExoPlayer + MediaSession (locked decision 4). HLS for the
    // rip server's live-stream path (playback.md §4.5).
    implementation(libs.androidx.media3.exoplayer)
    implementation(libs.androidx.media3.exoplayer.hls)
    implementation(libs.androidx.media3.session)
    implementation(libs.androidx.webkit)   // YouTube player: a message port only our local player page can reach

    // Settings persistence (additive-safe Preferences DataStore).
    implementation(libs.androidx.datastore.preferences)

    // QR generation for Jukebox Hero (jukebox.md §6.1) — pure-Java, offline.
    implementation(libs.zxing.core)
    // P2-SOC-2: link-a-device QR scanner (CameraX preview + analysis; zxing decodes, no ML Kit).
    implementation(libs.androidx.camera.core)
    implementation(libs.androidx.camera.camera2)
    implementation(libs.androidx.camera.lifecycle)
    implementation(libs.androidx.camera.view)

    // Apple Music for Android SDK (specs/applemusic.md §1). Vendored AARs — not
    // on Maven — wired as file dependencies (settings.gradle.kts sets
    // FAIL_ON_PROJECT_REPOS, so a module-level flatDir repo is rejected).
    //   musickitauth  : dev-token → Music-User-Token sign-in (auth activities).
    //   mediaplayback : full-track DRM controller (arm64/armv7 native .so only).
    implementation(files("libs/musickitauth-release-1.1.2.aar"))
    implementation(files("libs/mediaplayback-release-1.1.1.aar"))
    // ShazamKit for Android 2.1.1 (Apple portal AAR, vendored); its transitive needs (not declared by the AAR) are retrofit + converter-gson + gson.
    implementation(files("libs/shazamkit-android-release.aar"))
    implementation(libs.retrofit)
    implementation(libs.retrofit.converter.gson)
    implementation(libs.gson)
    // The auth activities extend AppCompatActivity — mandatory transitive dep the
    // AARs assume but don't declare (specs/applemusic.md §1, fact 0.4).
    implementation(libs.androidx.appcompat)

    // Decision D4 dependency sweep: later packages add files, not build lines.
    implementation(libs.androidx.material3.adaptive.navigation.suite)
    implementation(libs.androidx.compose.foundation)
    implementation(libs.androidx.work.runtime.ktx)
    implementation(libs.androidx.lifecycle.process)
    implementation(libs.androidx.security.crypto)
    implementation(libs.androidx.glance.appwidget)
    implementation(libs.androidx.media3.common)
    implementation(libs.play.services.location)
    implementation(libs.play.services.nearby) // P2-REM-9: Remote over Nearby Connections
    implementation(libs.play.services.auth) // YouTube phase 6: Google sign-in (AuthorizationClient, scope youtube)

    // STU-2: Oboe low-latency output (prefab; linked from cpp/pdjdsp).
    implementation(libs.oboe)

    // P2-SURF-12: AppFunctions (Gemini tools), runtime-gated on API 36+ (minSdk stays 35). The compiler is KSP.
    implementation(libs.androidx.appfunctions)
    implementation(libs.androidx.appfunctions.service)
    ksp(libs.androidx.appfunctions.compiler)

    debugImplementation(libs.androidx.ui.tooling)
    androidTestImplementation(platform(libs.androidx.compose.bom))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    debugImplementation("androidx.compose.ui:ui-test-manifest")

    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.androidx.work.testing)
}
