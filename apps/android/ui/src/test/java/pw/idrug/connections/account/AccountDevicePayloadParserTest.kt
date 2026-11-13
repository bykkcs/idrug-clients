package pw.idrug.connections.account

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class AccountDevicePayloadParserTest {
    @Test
    fun `device snapshot parses the strict backend contract`() {
        val snapshot = AccountDevicePayloadParser.parseSnapshot(
            """
                {
                  "limit": 5,
                  "used": 2,
                  "available": 3,
                  "over_limit": false,
                  "enforcement": "strict",
                  "panels": {"prague": {"status": "ok"}, "warsaw": {"status": "ok"}},
                  "devices": [
                    {
                      "id": "opaque-device-a",
                      "name": "Pixel 9 Pro XL",
                      "os": "Android",
                      "os_version": "17",
                      "model": "google Pixel 9 Pro XL",
                      "first_seen_at": "2026-07-17T18:43:00Z",
                      "last_used_at": "2026-07-30T12:00:00Z",
                      "state": "active",
                      "owner_name": "Ilya (ilyasadkovskiy)",
                      "is_mine": true,
                      "can_delete": true
                    },
                    {
                      "id": "opaque-device-b",
                      "name": "Laptop",
                      "os": "Windows",
                      "os_version": "11",
                      "model": null,
                      "first_seen_at": null,
                      "last_used_at": null,
                      "state": "syncing",
                      "owner_name": "Family member",
                      "is_mine": false,
                      "can_delete": false
                    }
                  ]
                }
            """.trimIndent()
        )

        assertEquals(5, snapshot.limit)
        assertEquals(2, snapshot.used)
        assertEquals(3, snapshot.available)
        assertFalse(snapshot.overLimit)
        assertEquals(listOf("prague", "warsaw"), snapshot.panels)
        assertEquals(AccountDeviceState.ACTIVE, snapshot.devices[0].state)
        assertEquals("opaque-device-a", snapshot.devices[0].id)
        assertTrue(snapshot.devices[0].canDelete)
        assertFalse(snapshot.devices[1].canDelete)
        assertEquals("Family member", snapshot.devices[1].ownerName)
        assertEquals(AccountDeviceState.SYNCING, snapshot.devices[1].state)
    }

    @Test
    fun `contract rejects limits above the product maximum`() {
        assertThrows(IllegalArgumentException::class.java) {
            AccountDevicePayloadParser.parseSnapshot(
                """
                    {
                      "limit": 6,
                      "used": 0,
                      "available": 6,
                      "over_limit": false,
                      "panels": [],
                      "devices": []
                    }
                """.trimIndent()
            )
        }
    }

    @Test
    fun `legacy device without platform metadata remains manageable`() {
        val snapshot = AccountDevicePayloadParser.parseSnapshot(
            """
                {
                  "limit": 5,
                  "used": 1,
                  "available": 4,
                  "over_limit": false,
                  "enforcement": "strict",
                  "panels": [],
                  "devices": [
                    {
                      "id": "legacy-opaque-device",
                      "name": "Unknown device",
                      "os": "",
                      "os_version": "",
                      "model": "",
                      "first_seen_at": null,
                      "last_used_at": null,
                      "state": "active",
                      "owner_name": null,
                      "is_mine": false,
                      "can_delete": true
                    }
                  ]
                }
            """.trimIndent()
        )

        assertEquals(null, snapshot.devices.single().os)
        assertEquals(null, snapshot.devices.single().osVersion)
        assertEquals(null, snapshot.devices.single().model)
        assertEquals(AccountDeviceState.ACTIVE, snapshot.devices.single().state)
    }

    @Test
    fun `synchronizing device can be unlinked but removing device cannot`() {
        assertTrue(AccountDeviceState.ACTIVE.canUnlink())
        assertTrue(AccountDeviceState.SYNCING.canUnlink())
        assertFalse(AccountDeviceState.REMOVING.canUnlink())
    }

    @Test
    fun `device endpoint never asks panels to refresh`() {
        val url = accountDevicesUrl("https://api.idrug.pw")
        assertEquals(null, url.query)
    }

    @Test
    fun `account summary uses the versioned non rotating endpoint`() {
        val url = accountSummaryUrl("https://api.idrug.pw/")

        assertEquals("https://api.idrug.pw/api/v1/me", url.toString())
    }

    @Test
    fun `opaque device id is encoded as one URL path segment`() {
        val url = accountDeviceDeleteUrl(
            baseUrl = "https://api.idrug.pw",
            deviceId = "opaque/id?with=query"
        )

        assertEquals(
            "/api/v1/me/devices/opaque%2Fid%3Fwith=query",
            url.encodedPath
        )
        assertEquals(null, url.query)
    }

    @Test
    fun `empty successful delete response completes removal`() {
        val removal = AccountDevicePayloadParser.parseRemoval(
            raw = "",
            requestedDeviceId = "opaque-a"
        )

        assertEquals(AccountDeviceRemovalStatus.COMPLETED, removal.status)
        assertEquals("opaque-a", removal.deviceId)
        assertTrue(removal.pendingPanels.isEmpty())
    }

    @Test
    fun `pending delete response preserves synchronizing panels`() {
        val removal = AccountDevicePayloadParser.parseRemoval(
            raw = """
                {
                  "status": "removing",
                  "device_id": "opaque-a",
                  "pending_panels": ["prague", "warsaw"]
                }
            """.trimIndent(),
            requestedDeviceId = "opaque-a"
        )

        assertEquals(AccountDeviceRemovalStatus.REMOVING, removal.status)
        assertEquals(listOf("prague", "warsaw"), removal.pendingPanels)
    }

    @Test
    fun `delete response cannot switch the requested opaque device`() {
        assertThrows(IllegalArgumentException::class.java) {
            AccountDevicePayloadParser.parseRemoval(
                raw = """
                    {
                      "status": "removing",
                      "device_id": "different-device",
                      "pending_panels": []
                    }
                """.trimIndent(),
                requestedDeviceId = "requested-device"
            )
        }
    }

    @Test
    fun `optimistic removal frees one slot immediately`() {
        val original = AccountDevicesSnapshot(
            limit = 5,
            used = 5,
            available = 0,
            overLimit = false,
            enforcement = "strict",
            panels = listOf("prague"),
            devices = listOf(
                device("opaque-a"),
                device("opaque-b")
            )
        )

        val pending = original.afterRemoval(
            AccountDeviceRemoval(
                status = AccountDeviceRemovalStatus.REMOVING,
                deviceId = "opaque-a",
                pendingPanels = listOf("prague")
            )
        )
        assertEquals(4, pending.used)
        assertEquals(1, pending.available)
        assertEquals(listOf("opaque-b"), pending.devices.map(AccountDevice::id))

        val completed = original.afterRemoval(
            AccountDeviceRemoval(
                status = AccountDeviceRemovalStatus.COMPLETED,
                deviceId = "opaque-a",
                pendingPanels = emptyList()
            )
        )
        assertEquals(4, completed.used)
        assertEquals(1, completed.available)
        assertEquals(listOf("opaque-b"), completed.devices.map(AccountDevice::id))
    }

    private fun device(id: String) = AccountDevice(
        id = id,
        name = "Device",
        os = "Android",
        osVersion = null,
        model = null,
        firstSeenAt = null,
        lastUsedAt = null,
        state = AccountDeviceState.ACTIVE,
        ownerName = "Owner",
        isMine = true,
        canDelete = true
    )
}
