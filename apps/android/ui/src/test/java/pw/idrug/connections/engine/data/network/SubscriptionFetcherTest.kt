package pw.idrug.connections.engine.data.network

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.URL

class SubscriptionFetcherTest {
    @Test fun incyRepresentationRetainsAndroidIdentity() {
        val identity = realIdentity()
        val headers = SubscriptionFetcher.requestHeaders(identity, SubscriptionFetcher.CacheValidators(),
            SubscriptionFetcher.RequestScope(), incyFormat = true)
        assertTrue(headers.getValue("User-Agent").startsWith("Incy (compatible; iDrugConnections/"))
        assertEquals(identity.hwid, headers["X-Hwid"])
        assertFalse(headers.containsKey("X-iDrug-Capabilities"))
    }

    @Test
    fun `profile update interval accepts positive hours`() {
        assertEquals(1L, SubscriptionFetcher.parseUpdateIntervalHours("1"))
        assertEquals(24L, SubscriptionFetcher.parseUpdateIntervalHours(" 24 "))
    }

    @Test
    fun `profile update interval ignores invalid values`() {
        assertNull(SubscriptionFetcher.parseUpdateIntervalHours(null))
        assertNull(SubscriptionFetcher.parseUpdateIntervalHours(""))
        assertNull(SubscriptionFetcher.parseUpdateIntervalHours("0"))
        assertNull(SubscriptionFetcher.parseUpdateIntervalHours("-1"))
        assertNull(SubscriptionFetcher.parseUpdateIntervalHours("hourly"))
    }

    @Test
    fun `same-origin redirect retains identity and validators`() {
        val identity = realIdentity()
        val validators = SubscriptionFetcher.CacheValidators(
            etag = "\"subscription-v1\"",
            lastModified = "Wed, 30 Jul 2026 10:00:00 GMT"
        )
        val scope = SubscriptionFetcher.RequestScope().afterRedirect(
            from = URL("https://subscriptions.example/path"),
            to = URL("https://SUBSCRIPTIONS.example:443/next")
        )

        val headers = SubscriptionFetcher.requestHeaders(identity, validators, scope)

        assertEquals(identity.hwid, headers["X-Hwid"])
        assertEquals(identity.deviceModel, headers["X-Device-Model"])
        assertEquals("\"subscription-v1\"", headers["If-None-Match"])
        assertEquals(identity.userAgent, headers["User-Agent"])
    }

    @Test
    fun `cross-origin redirect permanently strips device headers and validators`() {
        val identity = realIdentity()
        val validators = SubscriptionFetcher.CacheValidators(
            etag = "\"subscription-v1\"",
            lastModified = "Wed, 30 Jul 2026 10:00:00 GMT"
        )
        val original = URL("https://subscriptions.example/path")
        val external = URL("https://cdn.example.net/sub")
        val redacted = SubscriptionFetcher.RequestScope().afterRedirect(original, external)
        val returnedToOrigin = redacted.afterRedirect(external, original)

        val headers = SubscriptionFetcher.requestHeaders(
            identity,
            validators,
            returnedToOrigin
        )

        assertFalse(headers.containsKey("X-Hwid"))
        assertFalse(headers.containsKey("X-Device-OS"))
        assertFalse(headers.containsKey("X-Ver-OS"))
        assertFalse(headers.containsKey("X-Device-Model"))
        assertFalse(headers.containsKey("If-None-Match"))
        assertFalse(headers.containsKey("If-Modified-Since"))
        assertEquals(identity.crossOriginUserAgent, headers["User-Agent"])
        assertFalse(headers.getValue("User-Agent").contains("Pixel"))
    }

    @Test
    fun `validators are reset when identity revision changes or is missing`() {
        val validators = SubscriptionFetcher.CacheValidators(
            etag = "\"subscription-v1\"",
            lastModified = "Wed, 30 Jul 2026 10:00:00 GMT"
        )

        val matching = validators.scopedTo(
            storedIdentityRevision = "identity-a",
            requestIdentityRevision = "identity-a"
        )
        val changed = validators.scopedTo(
            storedIdentityRevision = "identity-a",
            requestIdentityRevision = "identity-b"
        )
        val legacy = validators.scopedTo(
            storedIdentityRevision = null,
            requestIdentityRevision = "identity-a"
        )

        assertEquals(validators, matching)
        assertTrue(changed.isEmpty)
        assertTrue(legacy.isEmpty)
    }

    private fun realIdentity(): SubscriptionRequestIdentity =
        SubscriptionRequestIdentityFactory.real(
            appVersion = "2.0.42",
            hwid = "0123456789abcdef",
            osVersion = "16",
            deviceManufacturer = "Google",
            deviceModel = "Pixel 9 Pro XL"
        )
}
