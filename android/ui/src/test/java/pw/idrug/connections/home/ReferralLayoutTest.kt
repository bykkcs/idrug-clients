package pw.idrug.connections.home

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReferralLayoutTest {
    @Test fun narrowContentStacksStats() {
        assertTrue(shouldStackReferralStats(224f, 1f))
        assertTrue(shouldStackReferralStats(279f, 1f))
    }

    @Test fun regularContentUsesTwoColumns() {
        assertFalse(shouldStackReferralStats(280f, 1f))
        assertFalse(shouldStackReferralStats(344f, 1.2f))
    }

    @Test fun largeTextStacksEvenOnWideScreens() {
        assertTrue(shouldStackReferralStats(344f, 1.3f))
        assertTrue(shouldStackReferralStats(600f, 2f))
    }
}
