package pw.idrug.connections.home

import java.util.Locale
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class AccountDeviceTimestampTest {
    @Test
    fun `valid backend timestamp gets a localized display date`() {
        assertNotNull(
            formatAccountDeviceTimestamp(
                raw = "2026-07-30T12:00:00Z",
                locale = Locale.US
            )
        )
    }

    @Test
    fun `malformed backend timestamp is never rendered raw`() {
        assertNull(
            formatAccountDeviceTimestamp(
                raw = "<script>not-a-date</script>",
                locale = Locale.US
            )
        )
    }
}
