package pw.idrug.connections.family

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class FamilyInviteStoreTest {
    @Test fun `accepts canonical family universal link`() {
        val token = "AbcdEFGH_1234567890"
        assertEquals(token, familyInviteTokenFromLink("https://idrug.pw/family/join/$token"))
    }

    @Test fun `rejects foreign host and short token`() {
        assertNull(familyInviteTokenFromLink("https://example.com/family/join/AbcdEFGH_1234567890"))
        assertNull(familyInviteTokenFromLink("https://idrug.pw/family/join/short"))
    }
}
