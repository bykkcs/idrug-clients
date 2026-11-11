package pw.idrug.connections.engine.data.model

import java.util.Locale
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull

/** Presentation category; deliberately independent of protocol, routing ownership and balancers. */
@Serializable
enum class LocationKind {
    @SerialName("smart") SMART,
    @SerialName("auto") AUTO,
    @SerialName("standard") STANDARD;

    val isSmart: Boolean get() = this == SMART || this == AUTO
}

object LocationClassifier {
    fun kind(profile: ProxyConfiguration): LocationKind = profile.locationKind
        ?: profile.fullProfile?.let { fromMetadata(it.xray) }
        ?: legacyKind(profile.name)

    /** Unknown explicit versions/kinds remain ordinary rather than overriding provider intent. */
    fun fromMetadata(source: JsonObject): LocationKind? {
        val meta = source["meta"] as? JsonObject ?: return null
        if ("idrug" !in meta) return null
        val idrug = meta["idrug"] as? JsonObject ?: return LocationKind.STANDARD
        val version = idrug["schemaVersion"] as? JsonPrimitive
        if (version == null || version.isString || version.intOrNull != 1) return LocationKind.STANDARD
        return when ((idrug["locationKind"] as? JsonPrimitive)?.contentOrNull) {
            "smart" -> LocationKind.SMART
            "auto" -> LocationKind.AUTO
            else -> LocationKind.STANDARD
        }
    }

    /** Compatibility only for recognizable legacy presentation labels, never engine features. */
    internal fun legacyKind(name: String): LocationKind {
        val label = name.substringBefore('|').trim()
        val words = WORDS.findAll(label.lowercase(Locale.ROOT)).joinToString(" ") { it.value }
        return when {
            words == "лучший для вас" || words == "best for you" -> LocationKind.AUTO
            "🧠" in label -> LocationKind.SMART
            else -> LocationKind.STANDARD
        }
    }

    private val WORDS = Regex("[\\p{L}\\p{N}]+")
}
