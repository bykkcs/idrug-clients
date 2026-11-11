package pw.idrug.connections.ota

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl

internal object OtaPolicy {
    const val MAX_METADATA_BYTES = 64L * 1024L
    const val MIN_APK_BYTES = 512L * 1024L
    const val MAX_APK_BYTES = 256L * 1024L * 1024L

    private val versionNamePattern = Regex("[0-9A-Za-z][0-9A-Za-z._+-]{0,63}")
    private val sha256Pattern = Regex("[0-9a-fA-F]{64}")
    private val languagePattern = Regex("[a-zA-Z]{2,8}")
    private val apkPathPattern = Regex("/downloads/android/idrug-connections-[0-9A-Za-z._+-]{1,80}\\.apk")

    fun validate(
        metadata: OtaMetadata,
        expectedPackageName: String,
        trustedBaseUrl: HttpUrl
    ) {
        require(trustedBaseUrl.isHttps) { "The update origin must use HTTPS" }
        require(metadata.versionCode > 0) { "Invalid version code" }
        require(versionNamePattern.matches(metadata.versionName)) { "Invalid version name" }
        require(metadata.packageName == expectedPackageName) { "Unexpected package name" }
        require(sha256Pattern.matches(metadata.sha256)) { "Invalid APK digest" }
        require(metadata.sizeBytes in MIN_APK_BYTES..MAX_APK_BYTES) { "Invalid APK size" }
        require(metadata.changelog.size <= 8) { "Too many changelog translations" }
        metadata.changelog.forEach { (language, text) ->
            require(languagePattern.matches(language)) { "Invalid changelog language" }
            require(text.length <= 4_000) { "Changelog is too large" }
        }
        require(metadata.publishedAt == null || metadata.publishedAt.length <= 64) {
            "Invalid publication timestamp"
        }

        val apkUrl = metadata.apkUrl.toHttpUrl()
        require(apkUrl.isHttps) { "The APK URL must use HTTPS" }
        require(apkUrl.host == trustedBaseUrl.host && apkUrl.port == trustedBaseUrl.port) {
            "The APK URL is outside the trusted update origin"
        }
        require(apkUrl.username.isEmpty() && apkUrl.password.isEmpty()) {
            "Credentials are not allowed in the APK URL"
        }
        require(apkUrl.fragment == null) { "Fragments are not allowed in the APK URL" }
        require(apkUrl.query == null && apkPathPattern.matches(apkUrl.encodedPath)) {
            "The APK URL is not a published Android release"
        }
    }

    fun trustedBaseUrl(rawBaseUrl: String): HttpUrl {
        val url = rawBaseUrl.trimEnd('/').toHttpUrl()
        require(url.isHttps) { "The API base URL must use HTTPS" }
        return url
    }
}
