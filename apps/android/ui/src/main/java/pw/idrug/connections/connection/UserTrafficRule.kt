package pw.idrug.connections.connection

import java.net.IDN
import java.net.Inet6Address
import java.net.InetAddress
import java.util.Locale
import java.util.UUID
import kotlinx.serialization.Serializable
import pw.idrug.connections.engine.data.model.DomainRuleType

@Serializable
enum class TrafficRuleAction {
    VPN,
    DIRECT,
    BLOCK
}

@Serializable
data class UserTrafficRule(
    val id: String,
    val name: String,
    val enabled: Boolean = true,
    val type: DomainRuleType,
    val value: String,
    val action: TrafficRuleAction
) {
    companion object {
        fun create(
            name: String,
            type: DomainRuleType,
            value: String,
            action: TrafficRuleAction
        ): UserTrafficRule = UserTrafficRule(
            id = UUID.randomUUID().toString(),
            name = name,
            type = type,
            value = value,
            action = action
        )
    }
}

internal object UserTrafficRuleValidator {
    private const val MAX_NAME_LENGTH = 80
    private const val MAX_VALUE_LENGTH = 512

    fun validate(rule: UserTrafficRule): UserTrafficRule {
        require(runCatching { UUID.fromString(rule.id) }.isSuccess) {
            "Некорректный идентификатор правила"
        }
        val normalizedName = rule.name.trim().take(MAX_NAME_LENGTH)
        val normalizedValue = normalize(rule.type, rule.value)
        require(normalizedValue.isNotEmpty()) { "Укажите условие правила" }
        require(normalizedValue.length <= MAX_VALUE_LENGTH) { "Условие правила слишком длинное" }
        return rule.copy(
            name = normalizedName.ifEmpty { normalizedValue },
            value = normalizedValue
        )
    }

    fun normalize(type: DomainRuleType, rawValue: String): String = when (type) {
        DomainRuleType.DOMAIN_SUFFIX -> normalizeDomain(rawValue)
        DomainRuleType.DOMAIN_KEYWORD -> rawValue.trim().lowercase(Locale.ROOT)
        DomainRuleType.IP_CIDR -> normalizeIpv4Cidr(rawValue)
        DomainRuleType.IP_CIDR6 -> normalizeIpv6Cidr(rawValue)
    }

    private fun normalizeDomain(rawValue: String): String {
        val candidate = rawValue.trim()
            .removePrefix("*.")
            .trimStart('.')
            .trimEnd('.')
            .lowercase(Locale.ROOT)
        require(candidate.isNotEmpty() && '/' !in candidate && ':' !in candidate) {
            "Введите домен без схемы и пути"
        }
        return runCatching { IDN.toASCII(candidate, IDN.USE_STD3_ASCII_RULES) }
            .getOrElse { throw IllegalArgumentException("Некорректный домен") }
            .lowercase(Locale.ROOT)
    }

    private fun normalizeIpv4Cidr(rawValue: String): String {
        val (address, prefixText) = splitCidr(rawValue)
        val prefix = prefixText.toIntOrNull()
            ?.takeIf { it in 0..32 }
            ?: throw IllegalArgumentException("Префикс IPv4 должен быть от 0 до 32")
        val octets = address.split('.')
        require(octets.size == 4) { "Некорректный IPv4 CIDR" }
        val bytes = octets.map {
            it.toIntOrNull()?.takeIf { value -> value in 0..255 }
                ?: throw IllegalArgumentException("Некорректный IPv4 CIDR")
        }
        return "${bytes.joinToString(".")}/$prefix"
    }

    private fun normalizeIpv6Cidr(rawValue: String): String {
        val (address, prefixText) = splitCidr(rawValue)
        val prefix = prefixText.toIntOrNull()
            ?.takeIf { it in 0..128 }
            ?: throw IllegalArgumentException("Префикс IPv6 должен быть от 0 до 128")
        require(':' in address) { "Некорректный IPv6 CIDR" }
        val parsed = runCatching { InetAddress.getByName(address) }.getOrNull()
        require(parsed is Inet6Address) { "Некорректный IPv6 CIDR" }
        val normalizedAddress = requireNotNull(parsed.hostAddress)
            .substringBefore('%')
            .lowercase(Locale.ROOT)
        return "$normalizedAddress/$prefix"
    }

    private fun splitCidr(rawValue: String): Pair<String, String> {
        val parts = rawValue.trim().split('/', limit = 2)
        require(parts.size == 2) { "Укажите сеть вместе с префиксом CIDR" }
        return parts[0].trim() to parts[1].trim()
    }
}

internal data class CompiledUserTrafficRule(
    val conditionKey: String,
    val type: DomainRuleType,
    val value: String,
    val action: String
)

internal object UserTrafficRuleCompiler {
    fun compile(rules: List<UserTrafficRule>): List<CompiledUserTrafficRule> =
        rules.asSequence()
            .filter(UserTrafficRule::enabled)
            .map { rule ->
                CompiledUserTrafficRule(
                    conditionKey = when (rule.type) {
                        DomainRuleType.DOMAIN_SUFFIX,
                        DomainRuleType.DOMAIN_KEYWORD -> "domainRules"
                        DomainRuleType.IP_CIDR,
                        DomainRuleType.IP_CIDR6 -> "ipRules"
                    },
                    type = rule.type,
                    value = rule.value,
                    action = when (rule.action) {
                        TrafficRuleAction.VPN -> "proxy_current"
                        TrafficRuleAction.DIRECT -> "direct"
                        TrafficRuleAction.BLOCK -> "reject"
                    }
                )
            }
            .toList()
}

internal fun reorderUserTrafficRules(
    rules: List<UserTrafficRule>,
    id: String,
    offset: Int
): List<UserTrafficRule> {
    if (offset == 0) return rules
    val from = rules.indexOfFirst { it.id == id }
    if (from < 0) return rules
    val to = (from + offset).coerceIn(rules.indices)
    if (from == to) return rules
    return rules.toMutableList().apply {
        add(to, removeAt(from))
    }
}
