package pw.idrug.connections.play

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class PlayPaymentProofTest {
    private val id = "00000000-0000-4000-8000-000000000001"

    @Test fun requestHashMatchesBackendFixture() {
        assertEquals("cYI-PAVpELkGkB6eKgW-hZ8zuJNPynRb27gsOw4j5DY",
            PlayPaymentProof.requestHash("fixture-token", id, "RU", 95))
    }

    @Test fun everyAuthorizationInputIsBound() {
        val original = PlayPaymentProof.requestHash("fixture-token", id, "RU", 95)
        assertNotEquals(original, PlayPaymentProof.requestHash("other-token", id, "RU", 95))
        assertNotEquals(original, PlayPaymentProof.requestHash("fixture-token", id, "KZ", 95))
        assertNotEquals(original, PlayPaymentProof.requestHash("fixture-token", id, "RU", 96))
        assertNotEquals(original, PlayPaymentProof.requestHash("fixture-token", id.dropLast(1) + "2", "RU", 95))
    }
}
