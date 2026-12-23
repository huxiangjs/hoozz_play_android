plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

/* The short git hash of the commit this build is compiled from,
 * injected into BuildConfig so the app can check for updates. */
fun gitCommitHash(): String {
    return try {
        val process = ProcessBuilder("git", "rev-parse", "--short=12", "HEAD")
                .directory(rootDir)
                .start()
        val output = process.inputStream.bufferedReader().readText().trim()
        if (process.waitFor() == 0 && output.isNotEmpty()) output else "unknown"
    } catch (e: Exception) {
        "unknown"
    }
}

android {
    namespace = "com.example.hoozz_play"
    compileSdk = flutter.compileSdkVersion
    // ndkVersion = flutter.ndkVersion
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    buildFeatures {
        buildConfig = true
    }

    sourceSets {
        named("main") {
            java.srcDir("src/main/java")
        }
    }

    externalNativeBuild {
        cmake {
            path = File("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.hoozz_play"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // minSdk 23 (Android 6): required by record_android 1.2.2+ (VA page
        // AEC wiring); Flutter's default is 21. Drops Android 5.x only.
        minSdk = 23
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        buildConfigField("String", "GIT_COMMIT_HASH", "\"${gitCommitHash()}\"")

        /* One APK that runs both on the arm64 phone and the x86_64
         * emulator (onnxruntime-android ships all ABIs; restricting to
         * these two keeps the others out of the APK). */
        ndk {
            abiFilters += "arm64-v8a"
            abiFilters += "x86_64"
        }
    }

    buildTypes {
        debug {
            isMinifyEnabled = false
            isShrinkResources = false
        }

        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")

            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    /* Every previous release shipped native libs compressed inside the APK
     * (extractNativeLibs=true). With the minSdk 23 / record_android 1.3.3
     * bump, AGP's default flipped to storing them uncompressed and the
     * release APK doubled (43 MB -> 98 MB: libonnxruntime alone went from
     * ~6 MB to ~17 MB per ABI). Pin legacy packaging to keep the APK small;
     * the cost is that libs are extracted on install, as before. */
    packagingOptions {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("com.github.felHR85:UsbSerial:6.1.0")

    // Voice Assistant: Silero VAD inference (model + state machine live in
    // this app's assets / SileroVad.kt). 1.17.3 is the newest release that
    // still declares minSdk 21 (the app keeps supporting API 21); 1.18+
    // require 24.
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.17.3")

    // FileProvider (share the downloaded APK with the package installer)
    implementation("androidx.core:core:1.13.1")

    // esp touch smart config
    implementation(project(":esptouch"))
}
