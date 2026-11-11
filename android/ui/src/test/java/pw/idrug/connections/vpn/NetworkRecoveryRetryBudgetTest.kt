package pw.idrug.connections.vpn

import org.junit.Assert.*
import org.junit.Test

class NetworkRecoveryRetryBudgetTest {
    @Test fun `stable failed path gets only two retries`() {
        val budget = NetworkRecoveryRetryBudget()
        assertEquals(500L, budget.nextDelay(1, 10, 0))
        assertEquals(2_000L, budget.nextDelay(1, 10, 0))
        repeat(5) { assertNull(budget.nextDelay(1, 10, 0)) }
    }

    @Test fun `new network interruption or user command gets its own bounded recovery`() {
        val budget = NetworkRecoveryRetryBudget()
        repeat(3) { budget.nextDelay(1, 10, 0) }
        assertEquals(500L, budget.nextDelay(1, 10, 1))
        assertEquals(500L, budget.nextDelay(1, 20, 0))
        assertEquals(500L, budget.nextDelay(2, 20, 0))
    }

    @Test fun `successful recovery retires the incident budget`() {
        val budget = NetworkRecoveryRetryBudget()
        repeat(3) { budget.nextDelay(1, 10, 0) }
        budget.reset()
        assertEquals(500L, budget.nextDelay(1, 10, 0))
    }
}
