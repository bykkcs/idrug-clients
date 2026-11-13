package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.model.DomainRule
import pw.idrug.connections.engine.data.model.DomainRuleType

class SmartRoutingRuleMergerTest {
    @Test
    fun `bundled service rules augment server rules without duplicates`() {
        val server = SmartRoutingRules(
            domainSuffixes = linkedSetOf("gemini.google.com"),
            ipv4Cidrs = linkedSetOf("1.2.3.0/24")
        )

        val merged = SmartRoutingRuleMerger.merge(
            server,
            listOf(
                DomainRule(DomainRuleType.DOMAIN_SUFFIX, " Gemini.Google.Com "),
                DomainRule(DomainRuleType.DOMAIN_SUFFIX, ".ai.google.dev"),
                DomainRule(DomainRuleType.DOMAIN_KEYWORD, "GenerativeAI"),
                DomainRule(DomainRuleType.IP_CIDR6, "2001:db8::/32")
            )
        )

        assertEquals(2, merged.domainSuffixes.size)
        assertTrue("ai.google.dev" in merged.domainSuffixes)
        assertTrue("generativeai" in merged.domainKeywords)
        assertTrue("2001:db8::/32" in merged.ipv6Cidrs)
    }

    @Test
    fun `compiler identity changes with code or bundled rules`() {
        val baseline = smartRoutingCompilerIdentity(2, "28:2867200")

        assertEquals("2:28:2867200", baseline)
        assertTrue(baseline != smartRoutingCompilerIdentity(3, "28:2867200"))
        assertTrue(baseline != smartRoutingCompilerIdentity(2, "29:2867200"))
    }
}
