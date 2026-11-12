package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import pw.idrug.connections.engine.data.model.DomainRuleType

class UserTrafficRuleValidatorTest {
    @Test
    fun `domain suffix is normalized without scheme-like wildcards`() {
        val result = UserTrafficRuleValidator.validate(
            UserTrafficRule.create(
                name = "",
                type = DomainRuleType.DOMAIN_SUFFIX,
                value = "*.ЯНДЕКС.РФ.",
                action = TrafficRuleAction.DIRECT
            )
        )

        assertEquals("xn--d1acpjx3f.xn--p1ai", result.value)
        assertEquals(result.value, result.name)
    }

    @Test
    fun `invalid cidr is rejected before persistence`() {
        assertThrows(IllegalArgumentException::class.java) {
            UserTrafficRuleValidator.validate(
                UserTrafficRule.create(
                    name = "bad",
                    type = DomainRuleType.IP_CIDR,
                    value = "300.1.1.1/40",
                    action = TrafficRuleAction.BLOCK
                )
            )
        }
    }

    @Test
    fun `ipv6 cidr is accepted and normalized`() {
        val result = UserTrafficRuleValidator.validate(
            UserTrafficRule.create(
                name = "v6",
                type = DomainRuleType.IP_CIDR6,
                value = "2001:db8::1/48",
                action = TrafficRuleAction.VPN
            )
        )

        assertEquals("2001:db8:0:0:0:0:0:1/48", result.value)
    }

    @Test
    fun `compiler preserves user order and maps actions for domain and cidr`() {
        val disabled = UserTrafficRule.create(
            "disabled",
            DomainRuleType.DOMAIN_SUFFIX,
            "disabled.example",
            TrafficRuleAction.BLOCK
        ).copy(enabled = false)
        val compiled = UserTrafficRuleCompiler.compile(
            listOf(
                UserTrafficRule.create(
                    "direct",
                    DomainRuleType.DOMAIN_SUFFIX,
                    "example.com",
                    TrafficRuleAction.DIRECT
                ),
                disabled,
                UserTrafficRule.create(
                    "vpn",
                    DomainRuleType.IP_CIDR,
                    "203.0.113.0/24",
                    TrafficRuleAction.VPN
                ),
                UserTrafficRule.create(
                    "block",
                    DomainRuleType.DOMAIN_KEYWORD,
                    "tracker",
                    TrafficRuleAction.BLOCK
                )
            )
        )

        assertEquals(listOf("direct", "proxy_current", "reject"), compiled.map { it.action })
        assertEquals(listOf("domainRules", "ipRules", "domainRules"), compiled.map { it.conditionKey })
    }

    @Test
    fun `rule reordering is bounded and stable`() {
        val first = UserTrafficRule.create(
            "first",
            DomainRuleType.DOMAIN_SUFFIX,
            "first.example",
            TrafficRuleAction.DIRECT
        )
        val second = UserTrafficRule.create(
            "second",
            DomainRuleType.DOMAIN_SUFFIX,
            "second.example",
            TrafficRuleAction.BLOCK
        )
        val third = UserTrafficRule.create(
            "third",
            DomainRuleType.DOMAIN_SUFFIX,
            "third.example",
            TrafficRuleAction.VPN
        )

        assertEquals(
            listOf(first, third, second),
            reorderUserTrafficRules(listOf(first, second, third), third.id, -1)
        )
        assertEquals(
            listOf(first, second, third),
            reorderUserTrafficRules(listOf(first, second, third), first.id, -1)
        )
    }
}
