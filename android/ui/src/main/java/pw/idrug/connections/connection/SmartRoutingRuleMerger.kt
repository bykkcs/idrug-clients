package pw.idrug.connections.connection

import java.util.Locale
import pw.idrug.connections.engine.data.model.DomainRule
import pw.idrug.connections.engine.data.model.DomainRuleType

internal data class SmartRoutingRules(
    val domainSuffixes: LinkedHashSet<String> = linkedSetOf(),
    val domainKeywords: LinkedHashSet<String> = linkedSetOf(),
    val ipv4Cidrs: LinkedHashSet<String> = linkedSetOf(),
    val ipv6Cidrs: LinkedHashSet<String> = linkedSetOf()
)

internal object SmartRoutingRuleMerger {
    fun merge(target: SmartRoutingRules, bundledRules: Iterable<DomainRule>): SmartRoutingRules {
        bundledRules.forEach { rule ->
            val value = rule.value.trim().takeIf(String::isNotEmpty) ?: return@forEach
            when (rule.type) {
                DomainRuleType.DOMAIN_SUFFIX -> target.domainSuffixes +=
                    value.lowercase(Locale.ROOT).trimStart('.')
                DomainRuleType.DOMAIN_KEYWORD -> target.domainKeywords +=
                    value.lowercase(Locale.ROOT)
                DomainRuleType.IP_CIDR -> target.ipv4Cidrs += value
                DomainRuleType.IP_CIDR6 -> target.ipv6Cidrs += value
            }
        }
        return target
    }
}
