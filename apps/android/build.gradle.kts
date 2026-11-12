plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.android) apply false
    id("org.jetbrains.kotlin.plugin.serialization") version "2.3.20" apply false
    id("com.google.gms.google-services") version "4.4.2" apply false

    kotlin("plugin.compose") version "2.3.20" apply false
}
