package pw.idrug.connections.connection

import java.util.UUID
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import pw.idrug.connections.engine.data.model.DomainRuleType

/**
 * Human-editable traffic-rule format for the supported JSON rule subset.
 *
 * A single object and an array of objects are both accepted. Conditions containing several values
 * are expanded into ordered atomic rules because the iDrug engine evaluates one condition per
 * [UserTrafficRule].
 */
internal object UserTrafficRulesTextCodec {
    private const val MAX_RULES = 256

    private val prettyJson = Json {
        prettyPrint = true
        ignoreUnknownKeys = true
    }

    fun encode(rules: List<UserTrafficRule>): String = prettyJson.encodeToString<JsonElement>(
        buildJsonArray {
            rules.forEach { rule ->
                add(
                    buildJsonObject {
                        put("id", rule.id)
                        put("name", rule.name)
                        put("enabled", rule.enabled)
                        put(
                            conditionKey(rule.type),
                            buildJsonArray { add(JsonPrimitive(rule.value)) }
                        )
                        put("outbound", outboundValue(rule.action))
                    }
                )
            }
        }
    )

    fun decode(
        raw: String,
        existingRules: List<UserTrafficRule> = emptyList()
    ): List<UserTrafficRule> {
        require(raw.isNotBlank()) { "Rule text is empty" }
        val root = prettyJson.parseToJsonElement(raw)
        val objects = when (root) {
            is JsonObject -> listOf(root)
            is JsonArray -> root.mapIndexed { index, item ->
                item as? JsonObject
                    ?: throw IllegalArgumentException("Rule ${index + 1} must be a JSON object")
            }
            else -> throw IllegalArgumentException("Use one JSON object or an array of objects")
        }

        val existingIds = existingRules.associateBy(
            keySelector = { it.type to it.value },
            valueTransform = UserTrafficRule::id
        )
        val usedIds = mutableSetOf<String>()
        val decoded = buildList {
            objects.forEachIndexed { objectIndex, item ->
                val action = parseAction(item)
                val enabled = item["enabled"]?.jsonPrimitive?.booleanOrNull ?: true
                val baseName = item.stringValue("name").orEmpty().trim()
                val conditions = parseConditions(item)
                require(conditions.isNotEmpty()) {
                    "Rule ${objectIndex + 1} needs domain_suffix, domain_keyword, or ip_cidr"
                }

                conditions.forEachIndexed { conditionIndex, (type, rawValue) ->
                    val normalizedValue = UserTrafficRuleValidator.normalize(type, rawValue)
                    val importedId = item.stringValue("id")
                        ?.takeIf { conditions.size == 1 }
                        ?.takeIf(::isUuid)
                    val stableId = sequenceOf(
                        importedId,
                        existingIds[type to normalizedValue],
                        UUID.randomUUID().toString()
                    ).filterNotNull().first { it !in usedIds }
                    usedIds += stableId

                    val name = when {
                        baseName.isBlank() -> normalizedValue
                        conditions.size == 1 -> baseName
                        else -> "$baseName · ${conditionIndex + 1}"
                    }
                    add(
                        UserTrafficRuleValidator.validate(
                            UserTrafficRule(
                                id = stableId,
                                name = name,
                                enabled = enabled,
                                type = type,
                                value = normalizedValue,
                                action = action
                            )
                        )
                    )
                }
            }
        }

        require(decoded.size <= MAX_RULES) { "Traffic rules limit is $MAX_RULES" }
        val duplicate = decoded.groupBy { it.type to it.value }
            .entries
            .firstOrNull { it.value.size > 1 }
        require(duplicate == null) {
            "Duplicate condition: ${duplicate?.key?.second.orEmpty()}"
        }
        return decoded
    }

    private fun parseConditions(item: JsonObject): List<Pair<DomainRuleType, String>> = buildList {
        addValues(item, "domain_suffix", DomainRuleType.DOMAIN_SUFFIX)
        addValues(item, "domain_keyword", DomainRuleType.DOMAIN_KEYWORD)
        item.values("ip_cidr").forEach { value ->
            add(
                (if (':' in value) DomainRuleType.IP_CIDR6 else DomainRuleType.IP_CIDR) to value
            )
        }
    }

    private fun MutableList<Pair<DomainRuleType, String>>.addValues(
        item: JsonObject,
        key: String,
        type: DomainRuleType
    ) {
        item.values(key).forEach { add(type to it) }
    }

    private fun JsonObject.values(key: String): List<String> = when (val value = get(key)) {
        null -> emptyList()
        is JsonPrimitive -> listOfNotNull(value.contentOrNull)
        is JsonArray -> value.mapIndexed { index, element ->
            (element as? JsonPrimitive)?.contentOrNull
                ?: throw IllegalArgumentException("$key[$index] must be text")
        }
        else -> throw IllegalArgumentException("$key must be text or an array of text")
    }

    private fun parseAction(item: JsonObject): TrafficRuleAction {
        val raw = item.stringValue("outbound")
            ?: item.stringValue("action")
            ?: throw IllegalArgumentException("Rule needs an outbound action")
        return when (raw.trim().lowercase()) {
            "proxy", "vpn", "current_vpn", "proxy_current" -> TrafficRuleAction.VPN
            "direct", "bypass" -> TrafficRuleAction.DIRECT
            "block", "reject" -> TrafficRuleAction.BLOCK
            else -> throw IllegalArgumentException("Unsupported outbound: $raw")
        }
    }

    private fun JsonObject.stringValue(key: String): String? =
        (get(key) as? JsonPrimitive)?.contentOrNull

    private fun conditionKey(type: DomainRuleType): String = when (type) {
        DomainRuleType.DOMAIN_SUFFIX -> "domain_suffix"
        DomainRuleType.DOMAIN_KEYWORD -> "domain_keyword"
        DomainRuleType.IP_CIDR,
        DomainRuleType.IP_CIDR6 -> "ip_cidr"
    }

    private fun outboundValue(action: TrafficRuleAction): String = when (action) {
        TrafficRuleAction.VPN -> "proxy"
        TrafficRuleAction.DIRECT -> "direct"
        TrafficRuleAction.BLOCK -> "block"
    }

    private fun isUuid(value: String): Boolean =
        runCatching { UUID.fromString(value) }.isSuccess
}
