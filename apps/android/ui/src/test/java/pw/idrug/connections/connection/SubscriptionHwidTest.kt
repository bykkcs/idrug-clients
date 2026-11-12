package pw.idrug.connections.connection

import org.junit.Assert.assertFalse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.network.SubscriptionRequestIdentityFactory

class SubscriptionHwidTest {
    @Test
    fun `uuid is a valid subscription hwid`() {
        assertTrue(isValidSubscriptionHwid("4139def9-6877-4771-b313-49e3119ba158"))
    }

    @Test
    fun `invalid hwids are rejected before creating a request`() {
        assertFalse(isValidSubscriptionHwid(""))
        assertFalse(isValidSubscriptionHwid("a".repeat(37)))
        assertFalse(isValidSubscriptionHwid("line\nbreak"))
        assertFalse(isValidSubscriptionHwid("contains space"))
    }

    @Test
    fun `real identity exposes the supplied Android model`() {
        val identity = SubscriptionRequestIdentityFactory.real(
            appVersion = "2.0.39",
            hwid = "0123456789abcdef",
            osVersion = "16",
            deviceManufacturer = "Google",
            deviceModel = "Pixel 9 Pro XL"
        )

        assertEquals("0123456789abcdef", identity.hwid)
        assertEquals("Android", identity.deviceOs)
        assertEquals("16", identity.osVersion)
        assertEquals("Google Pixel 9 Pro XL", identity.deviceModel)
        assertTrue(identity.userAgent.contains("Pixel 9 Pro XL"))
        assertFalse(identity.crossOriginUserAgent.contains("Pixel 9 Pro XL"))
        assertEquals(64, identity.validatorRevision.length)
    }

    @Test
    fun `substitute identity is stable and never uses supplied hardware data`() {
        val first = SubscriptionRequestIdentityFactory.substitute(
            appVersion = "2.0.39",
            hwid = "4139def9-6877-4771-b313-49e3119ba158"
        )
        val second = SubscriptionRequestIdentityFactory.substitute(
            appVersion = "2.0.39",
            hwid = "4139def9-6877-4771-b313-49e3119ba158"
        )

        assertEquals(first, second)
        assertEquals("Android", first.deviceOs)
        assertTrue(first.deviceModel.orEmpty().isNotBlank())
        assertFalse(first.userAgent.contains("Pixel 9 Pro XL"))
    }

    @Test
    fun `substitute identities are distributed across a broad device pool`() {
        val models = (0 until 64).map { suffix ->
            SubscriptionRequestIdentityFactory.substitute(
                appVersion = "2.0.41",
                hwid = "00000000-0000-0000-0000-${suffix.toString().padStart(12, '0')}"
            ).deviceModel
        }.toSet()

        assertTrue(models.size >= 12)
    }

    @Test
    fun `disabled identity sends no device headers or real model`() {
        val identity = SubscriptionRequestIdentityFactory.disabled("2.0.39")

        assertNull(identity.hwid)
        assertNull(identity.deviceOs)
        assertNull(identity.osVersion)
        assertNull(identity.deviceModel)
        assertFalse(identity.userAgent.contains("Pixel"))
    }

    @Test
    fun `identity cache revision changes with persisted identity epoch`() {
        val first = SubscriptionRequestIdentityFactory.real(
            appVersion = "2.0.42",
            hwid = "0123456789abcdef",
            osVersion = "16",
            deviceManufacturer = "Google",
            deviceModel = "Pixel 9 Pro XL",
            revision = 4
        )
        val next = SubscriptionRequestIdentityFactory.real(
            appVersion = "2.0.42",
            hwid = "0123456789abcdef",
            osVersion = "16",
            deviceManufacturer = "Google",
            deviceModel = "Pixel 9 Pro XL",
            revision = 5
        )

        assertFalse(first.validatorRevision == next.validatorRevision)
    }
}
