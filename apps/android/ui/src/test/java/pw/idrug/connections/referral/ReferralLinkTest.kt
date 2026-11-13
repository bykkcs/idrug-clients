package pw.idrug.connections.referral

import org.junit.Assert.*
import org.junit.Test

class ReferralLinkTest {
    @Test fun acceptsOnlyOwnedHttpsReferralLinks() {
        assertEquals("ABCD2345", referralCodeFromLink("https://idrug.pw/r/abcd2345"))
        assertEquals("ABCD2345", referralCodeFromLink("https://idrug.pw/r/ABCD2345/?source=tg"))
        listOf(null, "", "http://idrug.pw/r/ABCD2345", "https://fake.test/r/ABCD2345",
            "https://idrug.pw@fake.test/r/ABCD2345", "https://u@idrug.pw/r/ABCD2345",
            "https://idrug.pw:8080/r/ABCD2345", "https://idrug.pw/x/r/ABCD2345",
            "https://idrug.pw/r/ABC", "idrug:broken").forEach {
            assertNull(it, referralCodeFromLink(it))
        }
    }
}
