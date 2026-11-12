package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Test

class SubscriptionDetailsExpansionStateTest {
    @Test
    fun `expanded and collapsed choices survive preference decoding`() {
        val values = mapOf(
            subscriptionDetailsExpansionPreferenceKey("account") to true,
            subscriptionDetailsExpansionPreferenceKey("subscription::eu/1") to false
        )

        assertEquals(
            mapOf(
                "account" to true,
                "subscription::eu/1" to false
            ),
            decodeSubscriptionDetailsExpansionPreferences(values)
        )
    }

    @Test
    fun `unrelated malformed and empty preference entries are ignored`() {
        val values = mapOf<String, Any>(
            "selected_location" to "account::germany",
            subscriptionDetailsExpansionPreferenceKey("") to true,
            subscriptionDetailsExpansionPreferenceKey("legacy") to "true",
            subscriptionDetailsExpansionPreferenceKey("external") to false
        )

        assertEquals(
            mapOf("external" to false),
            decodeSubscriptionDetailsExpansionPreferences(values)
        )
    }
}
