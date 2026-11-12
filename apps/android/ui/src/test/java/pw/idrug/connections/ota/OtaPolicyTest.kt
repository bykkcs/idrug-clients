package pw.idrug.connections.ota

import java.util.Locale
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assert.assertEquals
import org.junit.Test

class OtaPolicyTest {
    private val trustedBase = "https://idrug.pw".toHttpUrl()

    @Test
    fun acceptsSameOriginSignedMetadataContract() {
        OtaPolicy.validate(validMetadata(), "pw.idrug.connections", trustedBase)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsCrossOriginApk() {
        OtaPolicy.validate(
            validMetadata().copy(apkUrl = "https://downloads.example/idrug.apk"),
            "pw.idrug.connections",
            trustedBase
        )
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsCleartextApk() {
        OtaPolicy.validate(
            validMetadata().copy(apkUrl = "http://idrug.pw/idrug.apk"),
            "pw.idrug.connections",
            trustedBase
        )
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsWrongPackage() {
        OtaPolicy.validate(
            validMetadata().copy(packageName = "example.attacker"),
            "pw.idrug.connections",
            trustedBase
        )
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsInvalidDigest() {
        OtaPolicy.validate(
            validMetadata().copy(sha256 = "not-a-digest"),
            "pw.idrug.connections",
            trustedBase
        )
    }

    @Test
    fun changelogUsesLocaleThenStableFallback() {
        val metadata = validMetadata().copy(
            changelog = mapOf("en" to "English", "ru" to "Русский")
        )
        assertEquals("Русский", metadata.localizedChangelog(Locale.forLanguageTag("ru")))
        assertEquals("English", metadata.localizedChangelog(Locale.forLanguageTag("de")))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsSameOriginApiInsteadOfReleaseFile() {
        OtaPolicy.validate(validMetadata().copy(apkUrl = "https://idrug.pw/api/account"),
            "pw.idrug.connections", trustedBase)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsSignedQueryOrCredentialsOnDownload() {
        OtaPolicy.validate(validMetadata().copy(apkUrl = validMetadata().apkUrl + "?token=unexpected"),
            "pw.idrug.connections", trustedBase)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsUnexpectedHttpsPort() {
        OtaPolicy.validate(validMetadata().copy(apkUrl = "https://idrug.pw:8443/downloads/android/idrug-connections-new.apk"),
            "pw.idrug.connections", trustedBase)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsOversizedDownloadBeforeNetworkRequest() {
        OtaPolicy.validate(validMetadata().copy(sizeBytes = OtaPolicy.MAX_APK_BYTES + 1),
            "pw.idrug.connections", trustedBase)
    }

    private fun validMetadata() = OtaMetadata(
        versionCode = 17,
        versionName = "2.0.2",
        packageName = "pw.idrug.connections",
        apkUrl = "https://idrug.pw/downloads/android/idrug-connections-2.0.2.apk",
        sha256 = "a".repeat(64),
        sizeBytes = 20L * 1024L * 1024L
    )
}
