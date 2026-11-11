package pw.idrug.connections.ota

import java.util.Locale
import kotlinx.serialization.Serializable

@Serializable
data class OtaMetadata(
    val versionCode: Int,
    val versionName: String,
    val packageName: String,
    val apkUrl: String,
    val sha256: String,
    val sizeBytes: Long,
    val changelog: Map<String, String> = emptyMap(),
    val publishedAt: String? = null
) {
    fun localizedChangelog(locale: Locale = Locale.getDefault()): String {
        val language = locale.language.lowercase(Locale.ROOT)
        return changelog[language]
            ?: changelog["en"]
            ?: changelog["ru"]
            ?: changelog.values.firstOrNull()
            ?: ""
    }
}
