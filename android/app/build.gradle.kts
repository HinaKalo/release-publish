import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Build-time settings that end up in the APK. Everything can be overridden from
// the command line (-Pname=value) or the environment, never at runtime, so the
// shipped defaults stay auditable:
//
//   relhubServerUrl     base URL of the release-publish server (default below)
//   relhubPublicKeys    comma-separated base64 Ed25519 keys the app pins; empty
//                       means "trust the first /v1/info answer" (see README)
//   relhubMarketAppId   the app id this market publishes itself under
//   relhubVersionCode   must match the published release manifest
//   relhubVersionName   MAJOR.MINOR.PATCH; code = major*10000 + minor*100 + patch
fun prop(name: String, fallback: String): String =
    (providers.gradleProperty(name).orNull ?: providers.environmentVariable(name.replace(Regex("([A-Z])"), "_$1").uppercase()).orNull ?: fallback)

fun String.asBuildConfigString(): String = "\"" + replace("\\", "\\\\").replace("\"", "\\\"") + "\""

val serverUrl = prop("relhubServerUrl", "https://release.moonl.cloud")
val publicKeys = prop("relhubPublicKeys", "")
val marketAppId = prop("relhubMarketAppId", "relhub-market")
val marketVersionName = prop("relhubVersionName", "0.1.0")
val marketVersionCode = prop("relhubVersionCode", "100")

android {
    namespace = "dev.relhub.market"
    compileSdk = 35

    defaultConfig {
        applicationId = "dev.relhub.market"
        minSdk = 26
        targetSdk = 35
        versionCode = marketVersionCode.toInt()
        versionName = marketVersionName

        buildConfigField("String", "SERVER_URL", serverUrl.asBuildConfigString())
        buildConfigField("String", "PUBLIC_KEYS", publicKeys.asBuildConfigString())
        buildConfigField("String", "MARKET_APP_ID", marketAppId.asBuildConfigString())
        buildConfigField("String", "ANDROID_PLATFORM", "\"android\"")
    }

    signingConfigs {
        System.getenv("RELHUB_MARKET_KEYSTORE")?.let { store ->
            create("release") {
                storeFile = file(store)
                storePassword = System.getenv("RELHUB_MARKET_STORE_PASSWORD")
                keyAlias = System.getenv("RELHUB_MARKET_KEY_ALIAS") ?: "relhub-market"
                keyPassword = System.getenv("RELHUB_MARKET_KEY_PASSWORD")
                    ?: System.getenv("RELHUB_MARKET_STORE_PASSWORD")
            }
        }
    }

    buildTypes {
        getByName("release") {
            isMinifyEnabled = false
            // Signed only when the operator provides a keystore; the debug key is
            // per machine and must never end up in a release. See android/README.md.
            signingConfigs.findByName("release")?.let { signingConfig = it }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }

    buildFeatures { compose = true; buildConfig = true }

    lint {
        abortOnError = true
        // The market reads every app's version through a <queries> block and
        // installs APKs itself; both are deliberate.
        disable += setOf("QueryPermissionsNeeded", "ExpiredTargetSdkVersion")
    }

    testOptions { unitTests.all { it.testLogging { events("failed") } } }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2024.12.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")

    testImplementation("junit:junit:4.13.2")
    // org.json lives inside Android; on the JVM the tests need the real thing.
    testImplementation("org.json:json:20240303")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.9.0")
}
