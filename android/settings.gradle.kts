import com.android.build.api.dsl.SettingsExtension

pluginManagement {
    repositories {
        gradlePluginPortal()
        google()
        mavenCentral()
    }
}

@Suppress("UnstableApiUsage")
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.settings") version "9.3.0"
}

rootProject.name = "idrugconnections-googleplay"

include(":ui")

configure<SettingsExtension> {
    compileSdk = 37
    minSdk = 24
    ndkVersion = "28.2.13676358"
}
