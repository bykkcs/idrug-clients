package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.model.DomainRuleType

class UserTrafficRulesTextCodecTest {
    @Test
    fun `decodes a single rule object and expands IP values`() {
        val rules = UserTrafficRulesTextCodec.decode(
            """
            {
              "name": "Direct networks",
              "ip_cidr": ["0.0.0.0/0", "::/0"],
              "outbound": "direct"
            }
            """.trimIndent()
        )

        assertEquals(2, rules.size)
        assertEquals(DomainRuleType.IP_CIDR, rules[0].type)
        assertEquals(DomainRuleType.IP_CIDR6, rules[1].type)
        assertTrue(rules.all { it.action == TrafficRuleAction.DIRECT })
    }

    @Test
    fun `round trip preserves atomic rule fields`() {
        val original = listOf(
            UserTrafficRule.create(
                name = "Example",
                type = DomainRuleType.DOMAIN_SUFFIX,
                value = "example.com",
                action = TrafficRuleAction.VPN
            ).copy(enabled = false)
        )

        val decoded = UserTrafficRulesTextCodec.decode(
            UserTrafficRulesTextCodec.encode(original),
            original
        )

        assertEquals(original, decoded)
    }

    @Test
    fun `accepts supported outbound aliases`() {
        val rules = UserTrafficRulesTextCodec.decode(
            """
            [
              {"domain_suffix": ["one.example"], "outbound": "proxy"},
              {"domain_keyword": "tracker", "outbound": "reject"}
            ]
            """.trimIndent()
        )

        assertEquals(TrafficRuleAction.VPN, rules[0].action)
        assertEquals(TrafficRuleAction.BLOCK, rules[1].action)
    }

    @Test
    fun `rejects rule without a supported condition`() {
        assertThrows(IllegalArgumentException::class.java) {
            UserTrafficRulesTextCodec.decode(
                """{"inbound":["mixed-in"],"outbound":"block"}"""
            )
        }
    }
}
