import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    // END: FlutterFire Configuration
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Standalone builds use their own app identity and never fall back to the
// Play upload key or to a debug key.
val previewChannel = System.getenv("DPLOYGO_APK_CHANNEL") ?: "store"
require(previewChannel in setOf("store", "preview", "ci")) {
    "DPLOYGO_APK_CHANNEL must be store, preview, or ci"
}
val standalone = previewChannel != "store"
val previewId = if (previewChannel == "ci") ".preview.ci" else ".preview"
val appLabel = when (previewChannel) {
    "ci" -> "DployGo CI Preview"
    "preview" -> "DployGo Preview"
    else -> "DployGo"
}
val linkScheme = when (previewChannel) {
    "ci" -> "dploygo-ci-preview"
    "preview" -> "dploygo-preview"
    else -> "dokploy-mobile"
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "it.billnice.apps.dokploy"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "it.billnice.apps.dokploy" + if (standalone) previewId else ""
        manifestPlaceholders["appLabel"] = appLabel
        manifestPlaceholders["appLinkScheme"] = linkScheme
        resValue("string", "dploygo_link_scheme", linkScheme)
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (standalone) {
            create("preview") {
                val path = requireNotNull(System.getenv("DPLOYGO_PREVIEW_KEYSTORE"))
                storeFile = file(path)
                require(storeFile?.isFile == true) { "Preview keystore is missing" }
                storePassword = requireNotNull(System.getenv("DPLOYGO_PREVIEW_STORE_PASSWORD"))
                keyAlias = requireNotNull(System.getenv("DPLOYGO_PREVIEW_KEY_ALIAS"))
                keyPassword = requireNotNull(System.getenv("DPLOYGO_PREVIEW_KEY_PASSWORD"))
            }
        }
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (standalone) {
                signingConfigs.getByName("preview")
            } else if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                // Local release builds remain possible; store CI always injects
                // key.properties and therefore uses the real release key.
                signingConfigs.getByName("debug")
            }
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

flutter {
    source = "../.."
}
