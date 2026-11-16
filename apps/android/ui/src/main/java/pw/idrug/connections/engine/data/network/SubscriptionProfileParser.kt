package pw.idrug.connections.engine.data.network

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.FullProxyProfile
import pw.idrug.connections.engine.data.model.FullProfileIdentity

/** Parses mixed share-link subscriptions plus INCY-compatible AmneziaWG containers. */
object SubscriptionProfileParser {
    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    data class Document(val profiles: List<ProxyConfiguration>, val resources: JsonObject? = null)

    fun parseDocument(raw: String): Document {
        val body = decodeEnvelope(raw)
        if (body.trimStart().startsWith("{")) {
            val root = json.parseToJsonElement(body) as? JsonObject
            if ((root?.get("type") as? JsonPrimitive)?.contentOrNull == "idrug-full-profiles") {
                require((root["version"] as? JsonPrimitive)?.contentOrNull == "1") { "Обновите приложение для этой подписки" }
                val resources = root["resources"] as? JsonObject ?: error("Нет правил подписки")
                FullProfileResources.validate(resources)
                val id = FullProfileResources.id(resources)
                val entries = root["profiles"] as? JsonArray ?: error("Нет профилей подписки")
                require(entries.size in 1..128)
                val profiles = entries.flatMap { entry ->
                    val obj = entry as? JsonObject ?: error("Некорректный профиль подписки")
                    if (obj["outbounds"] is JsonArray) listOf(FullProxyProfile.fromJson(obj, id).also {
                        pw.idrug.connections.engine.xray.FullProfileCompiler.validate(it.fullProfile!!, resources)
                    })
                    else parseJsonObject(obj).also { require(it.isNotEmpty() && it.size == (obj["servers"] as? JsonArray)?.size) { "Неподдерживаемый профиль подписки" } }
                }
                return Document(deduplicateAmneziaWg(profiles), resources)
            }
        }
        return Document(parseDecoded(body))
    }

    fun parse(raw: String): List<ProxyConfiguration> = parseDocument(raw).profiles

    /** Parses a body whose optional outer Base64 subscription envelope was already removed. */
    internal fun parseDecoded(body: String): List<ProxyConfiguration> {
        val firstContent = body.firstOrNull { !it.isWhitespace() }
        val parsed = when {
            AmneziaWgConfigSupport.looksLikeConfig(body) ->
                listOfNotNull(runCatching { AmneziaWgConfigSupport.fromConfig(body) }.getOrNull())
            firstContent == '{' || firstContent == '[' -> parseJson(body)
            else -> parseLines(body)
        }
        return deduplicateAmneziaWg(parsed)
    }

    fun decodeEnvelope(raw: String): String {
        // Raw JSON, quick configs and share-link lists are the common case. Recognize them before
        // compacting/copying a potentially multi-megabyte body for an unnecessary Base64 attempt.
        if (looksLikeDecodedBody(raw)) return raw
        return decodeOuterSubscription(raw) ?: raw
    }

    private fun decodeOuterSubscription(raw: String): String? {
        val decoded = AmneziaWgConfigSupport.decodeOuterBase64(raw) ?: return null
        return decoded.takeIf(::looksLikeDecodedBody)
    }

    private fun looksLikeDecodedBody(body: String): Boolean {
        val firstContent = body.firstOrNull { !it.isWhitespace() }
        return firstContent == '{' || firstContent == '[' ||
            ProxyConfiguration.parsableUrlPrefixes.any(body::contains) ||
            AmneziaWgConfigSupport.looksLikeConfig(body)
    }

    private fun parseLines(body: String): List<ProxyConfiguration> = body
        .lineSequence()
        .map(String::trim)
        .filter(String::isNotEmpty)
        .mapNotNull { line ->
            if (ProxyConfiguration.canParseUrl(line)) {
                runCatching { ProxyConfiguration.fromUrl(line) }.getOrNull()
            } else null
        }
        .toList()

    private fun parseJson(body: String): List<ProxyConfiguration> {
        val root = runCatching { json.parseToJsonElement(body) }.getOrNull() ?: return emptyList()
        return parseJsonElement(root)
    }

    private fun parseJsonElement(element: JsonElement): List<ProxyConfiguration> = when (element) {
        is JsonPrimitive -> element.contentOrNull
            ?.let { value -> runCatching { ProxyConfiguration.fromUrl(value) }.getOrNull() }
            ?.let(::listOf)
            .orEmpty()
        is JsonArray -> element.flatMap(::parseJsonElement)
        is JsonObject -> parseJsonObject(element)
    }

    private fun parseJsonObject(element: JsonObject): List<ProxyConfiguration> {
        if (element["outbounds"] is JsonArray) return listOf(FullProxyProfile.fromJson(element).also {
            pw.idrug.connections.engine.xray.FullProfileCompiler.validate(
                it.fullProfile!!,
                pw.idrug.connections.engine.xray.FullProfileCompiler.defaultStandaloneResources
            )
        })
        if (!element["type"]?.jsonPrimitive?.contentOrNull.equals("amneziawg", ignoreCase = true)) {
            return emptyList()
        }
        return (element["servers"] as? JsonArray).orEmpty().mapNotNull { serverElement ->
            val server = serverElement as? JsonObject ?: return@mapNotNull null
            val config = (server["config"] as? JsonPrimitive)?.contentOrNull ?: return@mapNotNull null
            val name = (server["name"] as? JsonPrimitive)?.contentOrNull
            runCatching {
                val text = if (AmneziaWgConfigSupport.looksLikeConfig(config)) config
                    else AmneziaWgConfigSupport.decodeOuterBase64(config) ?: error("Invalid AmneziaWG container")
                AmneziaWgConfigSupport.fromConfig(text, name)
            }.getOrNull()
        }
    }

    private fun deduplicateAmneziaWg(
        profiles: List<ProxyConfiguration>
    ): List<ProxyConfiguration> {
        val seenConfigs = HashSet<String>()
        return FullProfileIdentity.assign(profiles.filter { profile ->
            if (profile.outboundProtocol != OutboundProtocol.AMNEZIA_WG) return@filter true
            profile.amneziaWgConfig?.let(seenConfigs::add) ?: false
        })
    }
}
