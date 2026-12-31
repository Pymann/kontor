plugins {
    id("com.android.application")
}

// versionCode must rise with every build, or Android refuses the update:
// minutes since 2026-01-01 by the commit time of HEAD.  APK_VERSION_CODE
// overrides.
fun git(vararg args: String): String? = try {
    providers.exec { commandLine("git", *args) }.standardOutput.asText.get().trim()
        .ifEmpty { null }
} catch (e: Exception) {
    null
}
val apkVersionCode: Int = System.getenv("APK_VERSION_CODE")?.toIntOrNull()
    ?: run {
        val seconds = git("log", "-1", "--format=%ct")?.toLongOrNull()
            ?: (System.currentTimeMillis() / 1000)
        ((seconds - 1767225600L) / 60L).toInt().coerceAtLeast(1000)
    }
val apkVersionName: String =
    "0.1.0 build $apkVersionCode (${git("rev-parse", "--short=7", "HEAD") ?: "local"})"

android {
    namespace = "de.kontor.hypno"
    compileSdk = 35

    defaultConfig {
        applicationId = "de.kontor.hypno"
        minSdk = 24
        targetSdk = 35
        versionCode = apkVersionCode
        versionName = apkVersionName
    }

    // Fixed key, so that a new APK installs over the old one.  It is not in
    // the repo (the repo is public, and whoever holds the key can ship an
    // update of a remote-control app): tools/hooks/apk.aiml passes it from
    // <venv>/hypno-apk/ in HYPNO_KEYSTORE and HYPNO_KEYSTORE_PASS.  Never
    // replace it: a new key forces an uninstall.  The hook checks the
    // fingerprint.
    signingConfigs {
        create("hypno") {
            storeFile = file(System.getenv("HYPNO_KEYSTORE") ?: "missing-hypno.keystore")
            storePassword = System.getenv("HYPNO_KEYSTORE_PASS") ?: ""
            keyAlias = "hypno"
            keyPassword = System.getenv("HYPNO_KEYSTORE_PASS") ?: ""
            enableV1Signing = true
            enableV2Signing = true
            enableV3Signing = true
        }
    }

    buildTypes {
        getByName("release") {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("hypno")
        }
        getByName("debug") {
            signingConfig = signingConfigs.getByName("hypno")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation("androidx.webkit:webkit:1.12.1")
}
