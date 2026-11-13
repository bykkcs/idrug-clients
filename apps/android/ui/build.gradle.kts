@file:Suppress("UnstableApiUsage")

import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinCompile

val pkg: String = providers.gradleProperty("idrugconnectionsPackageName").get()
val apiBaseUrl: String = providers.gradleProperty("idrugconnectionsApiBaseUrl").get()
val productId: String = providers.gradleProperty("idrugconnectionsProductId").get()
val tunnelMtu: Int = providers.gradleProperty("idrugconnectionsTunnelMtu").get().toInt()
val xrayCoreVersion = "26.10.21"
val amneziaCoreVersion = "3.1.20260814"

plugins {
    alias(libs.plugins.android.application)
    id("org.jetbrains.kotlin.plugin.serialization")
    id("com.google.gms.google-services")
    kotlin("plugin.compose")
}

android {
    compileSdk = 37
    namespace = pkg
    // Keep native release builds reproducible. The generic ndk-bundle link may
    // point at a removed SDK installation on developer machines.
    ndkVersion = "28.2.13676358"

    buildFeatures {
        buildConfig = true
        compose = true
    }

    externalNativeBuild {
        ndkBuild {
            path = file("src/main/jni/Android.mk")
        }
    }

    defaultConfig {
        applicationId = pkg
        targetSdk = 36
        versionCode = providers.gradleProperty("idrugconnectionsVersionCode").get().toInt()
        versionName = providers.gradleProperty("idrugconnectionsVersionName").get()
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        buildConfigField("int", "MIN_SDK_VERSION", minSdk.toString())
        buildConfigField("String", "API_BASE_URL", "\"$apiBaseUrl\"")
        buildConfigField("String", "PRODUCT_ID", "\"$productId\"")
        // Google Play delivers application updates; APK self-install is excluded.
        buildConfigField("String", "DISTRIBUTION_CHANNEL", "\"googleplay\"")
        buildConfigField("boolean", "SELF_UPDATE_ENABLED", "false")
        buildConfigField("int", "TUNNEL_MTU", tunnelMtu.toString())
        buildConfigField("String", "XRAY_CORE_VERSION", "\"$xrayCoreVersion\"")
        buildConfigField("String", "AMNEZIA_CORE_VERSION", "\"$amneziaCoreVersion\"")

        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    // Release signing is supplied only through the local environment/Gradle
    // properties; no credentials are committed to the repository.
    val releaseStoreFile = providers.gradleProperty("idrugReleaseStoreFile")
        .orElse(providers.environmentVariable("IDRUG_KEYSTORE"))
    val releaseStorePassword = providers.gradleProperty("idrugReleaseStorePassword")
        .orElse(providers.environmentVariable("IDRUG_KEYSTORE_PASSWORD"))
    val releaseKeyAlias = providers.gradleProperty("idrugReleaseKeyAlias")
        .orElse(providers.environmentVariable("IDRUG_KEY_ALIAS"))
    val releaseKeyPassword = providers.gradleProperty("idrugReleaseKeyPassword")
        .orElse(providers.environmentVariable("IDRUG_KEY_PASSWORD"))
    if (releaseStoreFile.isPresent && releaseStorePassword.isPresent && releaseKeyAlias.isPresent && releaseKeyPassword.isPresent) {
        signingConfigs {
            create("production") {
                storeFile = file(releaseStoreFile.get())
                storePassword = releaseStorePassword.get()
                keyAlias = releaseKeyAlias.get()
                keyPassword = releaseKeyPassword.get()
            }
        }
        buildTypes.getByName("release").signingConfig = signingConfigs.getByName("production")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    packaging {
        jniLibs {
            // Only GoBackend is used. Root/kernel wg helpers are never called by this app.
            excludes += setOf("**/libwg.so", "**/libwg-quick.so")
        }
        resources {
            excludes += "META-INF/versions/9/OSGI-INF/MANIFEST.MF"
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles("proguard-android-optimize.txt", "proguard-rules.pro")
            packaging {
                resources {
                    excludes += "DebugProbesKt.bin"
                    excludes += "kotlin-tooling-metadata.json"
                    excludes += "META-INF/*.version"
                }
            }
        }
        debug {
            versionNameSuffix = "-debug"
        }
    }

    androidResources { generateLocaleConfig = true }

    lint {
        disable += "LongLogTag"
        warning += "MissingTranslation"
        warning += "ImpliedQuantity"
    }
}

val patchedXrayAar = layout.buildDirectory.file("patched-xray-$xrayCoreVersion/libXray-$xrayCoreVersion-patched.aar")
val buildPatchedXray = tasks.register<Exec>("buildPatchedXray") {
    group = "build"
    description = "Build the pinned Xray core with FakeDNS continuity and fail-closed socket setup"
    workingDir(rootDir)
    commandLine("bash", "scripts/build-patched-xray.sh", "android")
    inputs.file(rootProject.file("scripts/build-patched-xray.sh"))
    inputs.dir(rootProject.file("scripts/xray-patches"))
    inputs.file(rootProject.file("scripts/prepare-android-go.sh"))
    inputs.dir(rootProject.file("scripts/go-runtime"))
    inputs.dir(rootProject.file("scripts/native-path"))
    outputs.file(patchedXrayAar)
}

val boottimeAwgAar = layout.buildDirectory.file("awg-boottime/amneziawg-boottime.aar")
val buildBoottimeAwg = tasks.register<Exec>("buildBoottimeAwg") {
    group = "build"
    description = "Build the pinned AWG JNI backend with Android suspend-aware timers"
    workingDir(rootDir)
    commandLine("bash", "scripts/build-awg-boottime.sh")
    inputs.file(file("libs/amneziawg-tunnel-$amneziaCoreVersion.aar"))
    inputs.file(rootProject.file("scripts/build-awg-boottime.sh"))
    inputs.dir(rootProject.file("scripts/awg-patches"))
    inputs.file(rootProject.file("scripts/prepare-android-go.sh"))
    inputs.dir(rootProject.file("scripts/go-runtime"))
    inputs.dir(rootProject.file("scripts/native-path"))
    outputs.file(boottimeAwgAar)
}

val playGraphicsAar = layout.buildDirectory.file("play-graphics/graphics-path-1.1.0-play.aar")
val buildPlayGraphics = tasks.register<Exec>("buildPlayGraphics") {
    group = "build"
    description = "Rebuild pinned AndroidX Graphics native code with 16-KB RELRO alignment"
    workingDir(rootDir)
    commandLine("bash", "scripts/build-play-graphics.sh")
    inputs.file(rootProject.file("scripts/build-play-graphics.sh"))
    outputs.file(playGraphicsAar)
}

configurations.configureEach {
    exclude(group = "androidx.graphics", module = "graphics-path")
}

val playLicensesDir = layout.buildDirectory.dir("play-licenses")
abstract class PreparePlayLicenses : Sync() {
    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty
}
val preparePlayLicenses = tasks.register<PreparePlayLicenses>("preparePlayLicenses") {
    dependsOn(buildPatchedXray)
    outputDir.set(playLicensesDir)
    into(playLicensesDir.map { it.dir("licenses") })
    from(rootProject.file("THIRD_PARTY_NOTICES.md"))
    from(rootProject.file("ui/build/patched-xray-26.10.21/libxray/LICENSE")) { rename { "libXray-MIT.txt" } }
    from(rootProject.file("ui/build/patched-xray-26.10.21/xray-core/LICENSE")) { rename { "Xray-core-MPL-2.0.txt" } }
    from(file("src/main/jni/hev-socks5-tunnel/LICENSE")) { rename { "HEV-MIT.txt" } }
    from(file("src/main/jni/hev-socks5-tunnel/third-part/lwip/LICENSE")) { rename { "lwIP-BSD.txt" } }
    from(file("src/main/jni/hev-socks5-tunnel/third-part/hev-task-system/LICENSE")) { rename { "HEV-task-system-MIT.txt" } }
}
androidComponents.onVariants { variant ->
    variant.sources.assets?.addGeneratedSourceDirectory(preparePlayLicenses) { it.outputDir }
}

dependencies {
    implementation(files(patchedXrayAar).builtBy(buildPatchedXray))
    implementation(files(boottimeAwgAar).builtBy(buildBoottimeAwg))

    implementation(libs.androidx.compose.runtime)
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.text.google.fonts)
    implementation(libs.androidx.compose.ui.graphics)
    // Override older transitive native artifacts; verify actual ELF + RELRO alignment.
    implementation(files(playGraphicsAar).builtBy(buildPlayGraphics))
    implementation("androidx.datastore:datastore-preferences:1.2.1")
    implementation(libs.androidx.compose.foundation)
    implementation(libs.androidx.compose.animation)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material3.navigation.suite)
    implementation(libs.androidx.compose.material.icons.extended)
    implementation(libs.androidx.compose.ui.tooling.preview)
    debugImplementation(libs.androidx.compose.ui.tooling)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.coil.compose)
    implementation(libs.coil.network.okhttp)

    implementation(libs.androidx.annotation)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.work.runtime)
    implementation(libs.google.material)
    implementation(libs.kotlinx.coroutines.android)

    implementation(platform(libs.okhttp.bom))
    implementation(libs.okhttp)
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.brotli)

    implementation(platform(libs.firebase.bom))
    implementation(libs.firebase.messaging)
    implementation(libs.firebase.auth)
    implementation(libs.androidx.credentials)
    implementation(libs.androidx.credentials.play.services.auth)
    implementation(libs.google.id)
    implementation(libs.google.code.scanner)
    // Country lookup only. This client never launches Google Play purchases.
    implementation("com.android.billingclient:billing:9.1.0")
    implementation("com.google.android.play:integrity:1.6.0")

    coreLibraryDesugaring(libs.desugarJdkLibs)

    testImplementation(libs.junit)
    androidTestImplementation(libs.androidx.test.core.ktx)
    androidTestImplementation(libs.androidx.test.ext.junit.ktx)
    androidTestImplementation(libs.androidx.test.runner)
}

tasks.withType<KotlinCompile>().configureEach {
    compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
}

// Every release bundle must pass the actual packaged Play policy checks.
// Finalize the bundle task so a plain `:ui:bundleRelease` cannot skip them.
val verifyPlayReleaseBundle = tasks.register<Exec>("verifyPlayReleaseBundle") {
    group = "verification"
    workingDir(rootDir)
    commandLine(
        "bash", "scripts/verify-play-bundle.sh",
        layout.buildDirectory.file("outputs/bundle/release/ui-release.aab").get().asFile.absolutePath
    )
}
tasks.matching { it.name == "bundleRelease" }.configureEach {
    finalizedBy(verifyPlayReleaseBundle)
}
