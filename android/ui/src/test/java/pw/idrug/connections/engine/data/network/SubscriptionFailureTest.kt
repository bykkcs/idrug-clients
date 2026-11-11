package pw.idrug.connections.engine.data.network

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SubscriptionFailureTest {
    @Test
    fun `current iDrug headers map device limit from an HTTP 200 response`() {
        val failure = SubscriptionProblemParser.parse(
            responseStatus = 200,
            contentType = "text/plain",
            headers = mapOf(
                "X-iDrug-Sub-Status" to "device_limit",
                "X-iDrug-Message" to "RGV2aWNlIGxpbWl0IHJlYWNoZWQ=",
                "X-iDrug-Device-Limit" to "5",
                "X-iDrug-Device-Count" to "5",
                "X-iDrug-Manage-Url" to "https://idrug.pw/account/devices"
            ),
            body = ByteArray(0)
        )

        requireNotNull(failure)
        assertEquals(SubscriptionFailureReason.DEVICE_LIMIT_EXCEEDED, failure.reason)
        assertEquals(SubscriptionFailureRetryability.TERMINAL, failure.retryability)
        assertEquals("Device limit reached", failure.message)
        assertEquals(5, failure.problem?.limit)
        assertEquals(5, failure.problem?.used)
        assertEquals("https://idrug.pw/account/devices", failure.problem?.manageUrl)
    }

    @Test
    fun `RFC problem JSON maps retry metadata`() {
        val body = """
            {
              "type": "https://idrug.pw/problems/rate-limit",
              "title": "Too many requests",
              "status": 429,
              "detail": "Wait before refreshing again.",
              "code": "RATE_LIMITED",
              "retry_after": 60
            }
        """.trimIndent().toByteArray()

        val failure = SubscriptionProblemParser.parse(
            responseStatus = 429,
            contentType = "application/problem+json; charset=utf-8",
            headers = mapOf("Retry-After" to "120"),
            body = body
        )

        requireNotNull(failure)
        assertEquals(SubscriptionFailureReason.RATE_LIMITED, failure.reason)
        assertTrue(failure.isRetryable)
        assertEquals(120L, failure.problem?.retryAfterSeconds)
        assertEquals("Wait before refreshing again.", failure.message)
    }

    @Test
    fun `FastAPI detail object maps device failure extensions`() {
        val body = """
            {
              "detail": {
                "code": "DEVICE_LIMIT_EXCEEDED",
                "message": "Remove an old device first.",
                "limit": 5,
                "used": 5,
                "manage_url": "/account/devices"
              }
            }
        """.trimIndent().toByteArray()

        val failure = SubscriptionProblemParser.parse(
            responseStatus = 409,
            contentType = "application/json",
            headers = emptyMap(),
            body = body
        )

        requireNotNull(failure)
        assertEquals(SubscriptionFailureReason.DEVICE_LIMIT_EXCEEDED, failure.reason)
        assertEquals("Remove an old device first.", failure.message)
        assertEquals(5, failure.problem?.limit)
        assertEquals("/account/devices", failure.problem?.manageUrl)
    }

    @Test
    fun `device unlinked problem maps to the trusted device action reason`() {
        val failure = SubscriptionProblemParser.parse(
            responseStatus = 409,
            contentType = "application/problem+json",
            headers = emptyMap(),
            body = """
                {
                  "status": 409,
                  "code": "device_unlinked",
                  "detail": "This installation is no longer linked.",
                  "manage_url": "https://attacker.invalid/phish"
                }
            """.trimIndent().toByteArray()
        )

        requireNotNull(failure)
        assertEquals(SubscriptionFailureReason.DEVICE_REVOKED, failure.reason)
        assertEquals("https://attacker.invalid/phish", failure.problem?.manageUrl)
    }

    @Test
    fun `server errors are retryable while authorization failures are terminal`() {
        val unavailable = SubscriptionProblemParser.parse(
            responseStatus = 503,
            contentType = null,
            headers = emptyMap(),
            body = null
        )
        val denied = SubscriptionProblemParser.parse(
            responseStatus = 403,
            contentType = null,
            headers = emptyMap(),
            body = null
        )

        requireNotNull(unavailable)
        requireNotNull(denied)
        assertEquals(SubscriptionFailureReason.TEMPORARILY_UNAVAILABLE, unavailable.reason)
        assertTrue(unavailable.isRetryable)
        assertEquals(SubscriptionFailureReason.ACCESS_DENIED, denied.reason)
        assertFalse(denied.isRetryable)
    }

    @Test
    fun `ordinary successful response is not mistaken for a problem`() {
        assertNull(
            SubscriptionProblemParser.parse(
                responseStatus = 200,
                contentType = "text/plain",
                headers = mapOf("X-iDrug-Sub-Status" to "ok"),
                body = "vless://example".toByteArray()
            )
        )
    }

    @Test
    fun `repository enrichment preserves typed failure and retry policy`() {
        val original = SubscriptionProblemParser.parse(
            responseStatus = 503,
            contentType = null,
            headers = emptyMap(),
            body = null
        )
        requireNotNull(original)

        val enriched = original.retainingConfigurations(4)

        assertEquals(SubscriptionFailureReason.TEMPORARILY_UNAVAILABLE, enriched.reason)
        assertEquals(4, enriched.retainedConfigurationCount)
        assertTrue(enriched.retainsLastGoodConfigurations)
        assertEquals(
            SubscriptionFailureRetryability.RETRYABLE,
            enriched.subscriptionFailureRetryability()
        )
    }
}
