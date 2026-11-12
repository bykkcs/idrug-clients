package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Test

class ProfileIdentityReferencesTest {
    @Test fun ambiguousOldReserveMapsOnceInOriginalOrderWithoutAddingChoices() {
        val replacements = linkedMapOf("old" to listOf("first", "second"), "other" to listOf("third"))
        assertEquals(listOf("untouched", "first", "third"),
            ProfileIdentityReferences.reserves(listOf("untouched", "old", "other", "first"), replacements))
    }

    @Test fun currentObservationWinsOverMigratedLatencyAndReplayIsIdempotent() {
        val replacements = mapOf("old" to listOf("new", "ambiguous"))
        val existing = setOf("old|success|42", "new|success|12", "other|failed")
        val migrated = ProfileIdentityReferences.latency(existing, replacements)
        assertEquals(setOf("new|success|12", "other|failed"), migrated)
        assertEquals(migrated, ProfileIdentityReferences.latency(migrated, replacements))
        assertEquals(setOf("new|success|42"),
            ProfileIdentityReferences.latency(setOf("old|success|42"), replacements))
    }
}
