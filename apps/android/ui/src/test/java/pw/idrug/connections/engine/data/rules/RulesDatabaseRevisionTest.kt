package pw.idrug.connections.engine.data.rules

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class RulesDatabaseRevisionTest {
    @Test
    fun `bundled revision changes even when sqlite size stays constant`() {
        val oldRevision = RulesDatabase.bundledRulesRevision(27, 2_867_200L)
        val newRevision = RulesDatabase.bundledRulesRevision(28, 2_867_200L)

        assertEquals("27:2867200", oldRevision)
        assertNotEquals(oldRevision, newRevision)
    }
}
