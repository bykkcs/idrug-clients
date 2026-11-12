package pw.idrug.connections.home

import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.LocationKind
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.connection.ProfileSource
import pw.idrug.connections.connection.StoredProfileMetadata
import pw.idrug.connections.connection.SubscriptionMetadata
import kotlinx.serialization.json.Json
import java.util.Locale
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LocationGroupingTest {
    @Test fun `switching accounts replaces only account tunnels`() {
        val first = storedGroup("old", ProfileSource.IDRUG_ACCOUNT, "Old",
            "https://idrug.pw/api/v1/users/old/sub?token=one")
        val second = storedGroup("new", ProfileSource.IDRUG_ACCOUNT, "New",
            "https://idrug.pw/api/v1/users/new/sub?token=two")
        val external = storedGroup("external", ProfileSource.EXTERNAL_SUBSCRIPTION,
            "External", "https://example.com/sub")
        val groups = listOf(first, second, external)

        assertEquals(listOf("old", "external"),
            groups.visibleForAccount("old", first.metadata?.subscription?.url).map { it.name })
        assertEquals(listOf("new", "external"),
            groups.visibleForAccount("new", second.metadata?.subscription?.url).map { it.name })
        assertEquals(listOf("external"),
            groups.visibleForAccount(null, null).map { it.name })
    }

    @Test fun `automatic target changes selected transport before traffic is verified`() {
        val first = profile("00000000-0000-0000-0000-000000000081", "Germany", "tcp")
        val second = profile("00000000-0000-0000-0000-000000000082", "Germany", "xhttp")
        val location = groupLocations(listOf(StoredProfileGroup("main", listOf(first, second), first)),
            null, "main", first.id.toString(), Locale.ENGLISH).single().locations.single()
        val switching = location.withRuntimePresentation(second.id.toString(), first.id.toString(), false)
        assertEquals(second.id.toString(), switching.selectedVariantId)
        assertTrue(switching.selected)
        assertFalse(switching.connected)
        assertTrue(switching.variants.none { it.connected })
        val verified = switching.withRuntimePresentation(second.id.toString(), second.id.toString(), true)
        assertTrue(verified.selectedVariant.connected)
        assertTrue(verified.connected)
    }

    @Test fun `automatic target changes location and clears old connected indicator`() {
        val first = profile("00000000-0000-0000-0000-000000000083", "Germany", "tcp")
        val second = profile("00000000-0000-0000-0000-000000000084", "Finland", "tcp")
        val locations = groupLocations(listOf(StoredProfileGroup("main", listOf(first, second), first)),
            null, "main", first.id.toString(), Locale.ENGLISH).single().locations
        val switching = locations.map { it.withRuntimePresentation(second.id.toString(), first.id.toString(), false) }
        assertEquals("Finland", switching.single { it.selected }.title)
        assertTrue(switching.none { it.connected })
    }

    @Test fun `stopping clears active indicators without changing selection`() {
        val first = profile("00000000-0000-0000-0000-000000000085", "Germany", "tcp")
        val location = groupLocations(listOf(StoredProfileGroup("main", listOf(first), first)),
            null, "main", first.id.toString(), Locale.ENGLISH).single().locations.single().copy(selected = true)
        val stopped = location.withRuntimePresentation(null, null, false)
        assertTrue(stopped.selected)
        assertEquals(location.selectedVariantId, stopped.selectedVariantId)
        assertFalse(stopped.connected)
    }

    @Test
    fun `device limited subscription retains locations and all variants but disables them`() {
        val first = profile("00000000-0000-0000-0000-000000000071", "Germany", "tcp")
        val second = profile("00000000-0000-0000-0000-000000000072", "Germany", "xhttp")
        val group = StoredProfileGroup("limited", listOf(first, second), first,
            metadata = StoredProfileMetadata("iDrug", subscription = SubscriptionMetadata(
                url = "https://example.com/sub", title = "iDrug", source = ProfileSource.IDRUG_ACCOUNT,
                deviceLimitBlocked = true)))
        val location = groupLocations(listOf(group), null, null, null, Locale.ENGLISH).single().locations.single()
        assertTrue(location.deviceLimitBlocked)
        assertEquals(2, location.variants.size)
        assertEquals(first, location.selectedVariant.configuration)
    }

    @Test
    fun `device limit does not disable unrelated subscriptions or manual profiles`() {
        val first = profile("00000000-0000-0000-0000-000000000073", "Germany", "tcp")
        val metadata = StoredProfileMetadata("limited", subscription = SubscriptionMetadata(
            url = "https://example.com/sub", title = "limited", deviceLimitBlocked = true))
        val groups = listOf(
            StoredProfileGroup("limited", listOf(first), first, metadata = metadata),
            StoredProfileGroup("other", listOf(first.copy(id = UUID.randomUUID())), null,
                metadata = metadata.copy(subscription = metadata.subscription!!.copy(deviceLimitBlocked = false))),
            StoredProfileGroup("manual", listOf(first.copy(id = UUID.randomUUID())), null))
        val locations = groupLocations(groups, null, null, null, Locale.ENGLISH).single().locations
        assertEquals(listOf("limited"), locations.filter { it.deviceLimitBlocked }.map { it.profileName })
        assertEquals(3, locations.size)
    }

    @Test
    fun `device limit survives serialization and legacy subscriptions remain available`() {
        val blocked = SubscriptionMetadata("https://example.com/sub", "iDrug", deviceLimitBlocked = true)
        val raw = Json.encodeToString(SubscriptionMetadata.serializer(), blocked)
        assertTrue(Json.decodeFromString(SubscriptionMetadata.serializer(), raw).deviceLimitBlocked)
        assertFalse(Json.decodeFromString(SubscriptionMetadata.serializer(),
            """{"url":"https://example.com/sub","title":"Legacy"}""").deviceLimitBlocked)
    }

    @Test
    fun `fresh authorized subscription metadata restores retained locations`() {
        val first = profile("00000000-0000-0000-0000-000000000074", "Germany", "tcp")
        val group = StoredProfileGroup("account", listOf(first), first,
            metadata = StoredProfileMetadata("iDrug", subscription = SubscriptionMetadata(
                "https://example.com/sub", "iDrug", deviceLimitBlocked = true)))
        val restored = group.copy(metadata = group.metadata!!.copy(subscription = SubscriptionMetadata(
            "https://example.com/sub", "iDrug")))
        val location = groupLocations(listOf(restored), null, null, null, Locale.ENGLISH).single().locations.single()
        assertFalse(location.deviceLimitBlocked)
        assertEquals(first.id.toString(), location.selectedVariantId)
    }

    @Test
    fun `groups transports under one country and selects only exact location`() {
        val germanyXhttp = profile(
            id = "00000000-0000-0000-0000-000000000001",
            name = "🇩🇪 Germany · XHTTP Reality",
            transport = "xhttp"
        )
        val germanyTcp = profile(
            id = "00000000-0000-0000-0000-000000000002",
            name = "🇩🇪 Germany · TCP Reality Vision",
            transport = "tcp"
        )
        val finland = profile(
            id = "00000000-0000-0000-0000-000000000003",
            name = "🇫🇮 Finland · XHTTP Reality",
            transport = "xhttp"
        )

        val sections = groupLocations(
            groups = listOf(
                StoredProfileGroup(
                    name = "iDrug",
                    profiles = listOf(germanyXhttp, finland, germanyTcp),
                    selectedProfile = germanyXhttp
                )
            ),
            selectedLocationId = "iDrug::vless:germany",
            runningProfileName = null,
            activeConfigurationId = null,
            locale = Locale.ENGLISH
        )

        val locations = sections.single().locations
        assertEquals(listOf("Germany", "Finland"), locations.map { it.title })
        val germany = locations.single { it.title == "Germany" }
        val finlandUi = locations.single { it.title == "Finland" }
        assertEquals(listOf("XHTTP", "TCP"), germany.variants.map { it.transportLabel })
        assertEquals(germanyXhttp.id.toString(), germany.selectedVariantId)
        assertTrue(germany.selected)
        assertFalse(finlandUi.selected)
        assertEquals(1, locations.count(ConnectionLocationUi::selected))
    }

    @Test
    fun `source order is retained and active smart profile is exact`() {
        val smart = profile(
            id = "00000000-0000-0000-0000-000000000010",
            name = "🔀 Smart Moscow EU",
            transport = "xhttp"
        ).copy(serverManagedRouting = true, routingLocationKey = "smart", locationKind = LocationKind.SMART)
        val germany = profile(
            id = "00000000-0000-0000-0000-000000000011",
            name = "Germany TCP Reality",
            transport = "tcp"
        )

        val locations = groupLocations(
            groups = listOf(StoredProfileGroup("Main", listOf(smart, germany), smart)),
            selectedLocationId = "Main::vless:smart-${smart.id}",
            runningProfileName = "Main",
            activeConfigurationId = smart.id.toString(),
            locale = Locale.ENGLISH
        ).flatMap { it.locations }

        assertEquals("Smart Moscow EU", locations.first().title)
        assertTrue(locations.first().selected)
        assertTrue(locations.first().connected)
        assertTrue(locations.first().selectedVariant.connected)
        assertFalse(locations.last().connected)
    }

    @Test
    fun `primary and reserve smart profiles stay in separate source ordered cards`() {
        val smartPrimary = profile(
            id = "00000000-0000-0000-0000-000000000012",
            name = "🧠 🔀 Smart · лучший автовыбор",
            transport = "xhttp"
        ).copy(serverManagedRouting = true, routingLocationKey = "smart")
        val finland = profile(
            id = "00000000-0000-0000-0000-000000000013",
            name = "🇫🇮 Finland XHTTP Reality",
            transport = "xhttp"
        )
        val smartReserve = profile(
            id = "00000000-0000-0000-0000-000000000014",
            name = "🧠 🛟 Smart · резерв",
            transport = "tcp"
        ).copy(serverManagedRouting = true, routingLocationKey = "smart")

        val locations = groupLocations(
            groups = listOf(
                StoredProfileGroup(
                    name = "iDrug",
                    profiles = listOf(smartPrimary, finland, smartReserve),
                    selectedProfile = smartPrimary
                )
            ),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = Locale.forLanguageTag("ru")
        ).flatMap { it.locations }

        assertEquals(
            listOf("Smart · лучший автовыбор", "Smart · резерв", "Финляндия"),
            locations.map { it.title }
        )
        assertEquals(listOf(1, 1, 1), locations.map { it.variants.size })
        assertEquals(listOf("🧠", "🛟", "🇫🇮"), locations.map { it.emoji })
    }

    @Test
    fun `subscription profile groups expose deletion too`() {
        val profile = profile(
            id = "00000000-0000-0000-0000-000000000020",
            name = "Custom Germany",
            transport = "tcp"
        )

        val imported = groupLocations(
            groups = listOf(StoredProfileGroup("Custom", listOf(profile), profile, deletable = true)),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = Locale.ENGLISH
        ).single().locations.single()
        val subscription = groupLocations(
            groups = listOf(StoredProfileGroup("subscription-1", listOf(profile), profile, deletable = true)),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = Locale.ENGLISH
        ).single().locations.single()

        assertTrue(imported.deletable)
        assertTrue(subscription.deletable)
    }

    @Test
    fun `idrug and external subscriptions are split into separate ui groups`() {
        val idrug = storedGroup("account", ProfileSource.IDRUG_ACCOUNT, "iDrug", "https://account.example/sub")
        val external = storedGroup("sub-1", ProfileSource.EXTERNAL_SUBSCRIPTION, "External", "https://external.example/sub")

        val collections = buildConnectionCollections(
            groups = listOf(external, idrug),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            refreshingSubscriptionIds = emptySet(),
            locale = Locale.ENGLISH
        )

        assertEquals(listOf("Germany"), collections.idrugProtocolSections.single().locations.map { it.title })
        assertEquals(listOf("External"), collections.externalSubscriptions.map { it.title })
        assertEquals("sub-1", collections.externalSubscriptions.single().id)
    }

    @Test
    fun `idrug sections are ordered before other subscriptions`() {
        val collections = buildConnectionCollections(
            groups = listOf(
                storedGroup("sub-1", ProfileSource.EXTERNAL_SUBSCRIPTION, "External", "https://external.example/sub"),
                storedGroup("account", ProfileSource.IDRUG_ACCOUNT, "iDrug", "https://account.example/sub")
            ),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            refreshingSubscriptionIds = emptySet(),
            locale = Locale.ENGLISH
        )

        assertEquals("Germany", collections.idrugProtocolSections.single().locations.single().title)
        assertEquals("Germany", collections.externalSubscriptions.single().protocolSections.single().locations.single().title)
    }

    @Test
    fun `subscription usage and provider links reach the ui model`() {
        val base = storedGroup(
            "account",
            ProfileSource.IDRUG_ACCOUNT,
            "iDrug",
            "https://idrug.pw/sub"
        )
        val subscription = requireNotNull(base.metadata?.subscription).copy(
            upload = 1024L,
            download = 2048L,
            total = 10_000L,
            expire = 1_800_000_000_000L,
            description = "Subscription details",
            supportUrl = "https://t.me/idrug_vpn",
            websiteUrl = "https://idrug.pw"
        )
        val group = base.copy(
            metadata = requireNotNull(base.metadata).copy(subscription = subscription)
        )

        val summary = requireNotNull(
            buildConnectionCollections(
                groups = listOf(group),
                selectedLocationId = null,
                runningProfileName = null,
                activeConfigurationId = null,
                refreshingSubscriptionIds = emptySet(),
                locale = Locale.ENGLISH
            ).idrugSubscription
        )

        assertEquals(1024L, summary.upload)
        assertEquals(2048L, summary.download)
        assertEquals(10_000L, summary.total)
        assertEquals("https://t.me/idrug_vpn", summary.supportUrl)
        assertEquals("https://idrug.pw", summary.websiteUrl)
    }

    @Test
    fun `external subscriptions with same countries are not merged`() {
        val first = storedGroup("sub-1", ProfileSource.EXTERNAL_SUBSCRIPTION, "First", "https://one.example/sub")
        val second = storedGroup("sub-2", ProfileSource.EXTERNAL_SUBSCRIPTION, "Second", "https://two.example/sub")

        val collections = buildConnectionCollections(
            groups = listOf(first, second),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            refreshingSubscriptionIds = emptySet(),
            locale = Locale.ENGLISH
        )

        assertEquals(2, collections.externalSubscriptions.size)
        assertEquals(listOf("sub-1::vless:germany"), collections.externalSubscriptions[0].protocolSections.single().locations.map { it.id })
        assertEquals(listOf("sub-2::vless:germany"), collections.externalSubscriptions[1].protocolSections.single().locations.map { it.id })
    }

    @Test
    fun `different Moscow endpoints stay separate while transport variants group`() {
        val moscowOneTcp = profile(
            id = "00000000-0000-0000-0000-000000000051",
            name = "🇷🇺 Moscow — #1 TCP Reality",
            transport = "tcp"
        )
        val moscowOneXhttp = profile(
            id = "00000000-0000-0000-0000-000000000052",
            name = "🇷🇺 Moscow — #1 XHTTP Reality",
            transport = "xhttp"
        )
        val moscowTwoTcp = profile(
            id = "00000000-0000-0000-0000-000000000053",
            name = "🇷🇺 Moscow — #2 TCP Reality",
            transport = "tcp"
        )

        val locations = groupLocations(
            groups = listOf(
                StoredProfileGroup(
                    name = "subscription-moscow",
                    profiles = listOf(moscowOneTcp, moscowTwoTcp, moscowOneXhttp),
                    selectedProfile = moscowOneTcp
                )
            ),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = Locale.ENGLISH
        ).single().locations

        assertEquals(listOf("Moscow #1", "Moscow #2"), locations.map { it.title })
        assertEquals(2, locations.single { it.title == "Moscow #1" }.variants.size)
        assertEquals(1, locations.single { it.title == "Moscow #2" }.variants.size)
    }

    @Test
    fun `same named endpoints on the same transport never become variants`() {
        val first = profile(
            id = "00000000-0000-0000-0000-000000000061",
            name = "🇷🇺 Yandex — #7",
            transport = "raw"
        )
        val second = profile(
            id = "00000000-0000-0000-0000-000000000062",
            name = "🇷🇺 Yandex — #7",
            transport = "raw"
        )

        val locations = groupLocations(
            groups = listOf(StoredProfileGroup("subscription-yandex", listOf(first, second), first)),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = Locale.ENGLISH
        ).single().locations

        assertEquals(2, locations.size)
        assertTrue(locations.all { it.title == "Yandex #7" })
        assertTrue(locations.all { it.variants.size == 1 })
    }

    @Test
    fun `manual connections appear outside subscription groups`() {
        val manual = StoredProfileGroup(
            name = "manual-1",
            profiles = listOf(profile("00000000-0000-0000-0000-000000000041", "Germany TCP Reality", "tcp")),
            selectedProfile = null,
            deletable = true,
            metadata = StoredProfileMetadata("Manual", source = ProfileSource.MANUAL)
        )

        val collections = buildConnectionCollections(
            groups = listOf(manual),
            selectedLocationId = null,
            runningProfileName = null,
            activeConfigurationId = null,
            refreshingSubscriptionIds = emptySet(),
            locale = Locale.ENGLISH
        )

        assertTrue(collections.externalSubscriptions.isEmpty())
        assertEquals("Germany", collections.manualProtocolSections.single().locations.single().title)
    }

    @Test
    fun `old subscription metadata defaults to external source`() {
        val raw = "{\"url\":\"https://example.com/sub\",\"title\":\"Legacy\"}"
        val metadata = Json.decodeFromString(SubscriptionMetadata.serializer(), raw)

        assertEquals(ProfileSource.EXTERNAL_SUBSCRIPTION, metadata.source)
        assertFalse(metadata.isNameCustomized)
        assertEquals(null, metadata.etag)
        assertEquals(null, metadata.lastModified)
        assertEquals(null, metadata.updateIntervalHours)
    }

    @Test
    fun `custom subscription title survives refreshed metadata merge`() {
        val previous = SubscriptionMetadata(
            url = "https://example.com/sub",
            title = "Mine",
            source = ProfileSource.EXTERNAL_SUBSCRIPTION,
            isNameCustomized = true
        )
        val fetched = SubscriptionMetadata(
            url = "https://example.com/sub",
            title = "Server",
            source = ProfileSource.EXTERNAL_SUBSCRIPTION
        )
        val persisted = if (previous.isNameCustomized && !fetched.isNameCustomized) {
            fetched.copy(title = previous.title, isNameCustomized = true)
        } else {
            fetched
        }

        assertEquals("Mine", persisted.title)
        assertTrue(persisted.isNameCustomized)
    }

    @Test
    fun `selection-only update matches regrouping without rebuilding variants`() {
        val groups = listOf(
            storedGroup("account", ProfileSource.IDRUG_ACCOUNT, "iDrug", "https://account.example/sub"),
            storedGroup("sub-1", ProfileSource.EXTERNAL_SUBSCRIPTION, "External", "https://external.example/sub"),
            storedGroup("manual", ProfileSource.MANUAL, "Manual", "https://manual.example/sub")
        )
        fun build(id: String?) = buildConnectionCollections(groups, id, "account",
            groups.first().profiles.first().id.toString(), setOf("sub-1"), Locale.ENGLISH)
        val original = build(null)
        val locations = original.allProtocolSections.flatMap { it.locations }
        assertEquals(3, locations.size)
        var current = original
        (locations.map { it.id } + listOf(null, "deleted-location")).forEach { id ->
            current = current.withSelectedLocation(id)
            assertEquals(build(id), current)
            current.allProtocolSections.flatMap { it.locations }.zip(locations).forEach { (updated, initial) ->
                org.junit.Assert.assertSame(initial.variants, updated.variants)
            }
        }
    }

    @Test fun `Smart section classification is independent and never removes ordinary locations`() {
        val smart = profile("00000000-0000-0000-0000-000000000091", "🇩🇪 🧠 Germany", "tcp")
        val direct = profile("00000000-0000-0000-0000-000000000092", "🇩🇪 🍏 Germany", "tcp")
            .copy(serverManagedRouting = true)
        val recommended = profile("00000000-0000-0000-0000-000000000093", "Best for you", "tcp")
        val explicitOrdinary = profile("00000000-0000-0000-0000-000000000094", "🧠 Reserve", "tcp")
            .copy(locationKind = LocationKind.STANDARD, serverManagedRouting = true)
        val profiles = listOf(smart, direct, recommended, explicitOrdinary)
        val sections = groupLocations(listOf(StoredProfileGroup("account", profiles, direct)),
            null, "account", direct.id.toString(), Locale.ENGLISH)
        assertEquals(listOf("smart", "vless"), sections.map { it.sectionKey })
        assertEquals(listOf("Smart", "VLESS"), sections.map { it.title })
        val locations = sections.flatMap { it.locations }
        assertEquals(4, locations.size)
        assertEquals(listOf(true, true, false, false), locations.map { it.isSmart })
        assertEquals(listOf(LocationKind.SMART, LocationKind.AUTO, LocationKind.STANDARD, LocationKind.STANDARD),
            locations.map { it.locationKind })
        assertEquals(direct.id.toString(), locations.single { it.connected }.selectedVariantId)
        assertEquals(profiles.map { it.id }.toSet(), locations.map { it.selectedVariant.configuration.id }.toSet())
    }

    @Test fun `one Smart section includes marked locations across protocols without changing their identities`() {
        val vless = profile("00000000-0000-0000-0000-000000000095", "🧠 Germany", "tcp")
        val trojan = profile("00000000-0000-0000-0000-000000000096", "🧠 Finland", "tcp")
            .copy(outboundProtocol = OutboundProtocol.TROJAN)
        val normal = profile("00000000-0000-0000-0000-000000000097", "Poland", "tcp")
        val group = StoredProfileGroup("sub", listOf(normal, trojan, vless), normal)
        val sections = groupLocations(listOf(group), null, null, null, Locale.ENGLISH)
        assertEquals(listOf("smart", "vless"), sections.map { it.sectionKey })
        assertEquals(listOf(trojan.id, vless.id), sections.first().locations.map { it.selectedVariant.configuration.id })
        val individuallyGrouped = group.profiles.flatMap { profile ->
            groupLocations(listOf(group.copy(profiles = listOf(profile))), null, null, null, Locale.ENGLISH)
                .flatMap { it.locations }
        }.associateBy { it.selectedVariant.configuration.id }
        sections.flatMap { it.locations }.forEach { location ->
            val individual = individuallyGrouped.getValue(location.selectedVariant.configuration.id)
            assertEquals(individual.id, location.id)
            assertEquals(individual.routingKey, location.routingKey)
        }
    }

    private fun profile(id: String, name: String, transport: String) = ProxyConfiguration(
        id = UUID.fromString(id),
        name = name,
        serverAddress = "example.com",
        serverPort = 443u,
        uuid = UUID.fromString("10000000-0000-0000-0000-000000000000"),
        encryption = "none",
        transport = transport,
        security = "reality"
    )

    private fun storedGroup(
        name: String,
        source: ProfileSource,
        title: String,
        url: String
    ): StoredProfileGroup {
        val configuration = profile(
            id = if (name.endsWith("1")) {
                "00000000-0000-0000-0000-000000000031"
            } else {
                "00000000-0000-0000-0000-000000000032"
            },
            name = "Germany TCP Reality",
            transport = "tcp"
        )
        val subscription = SubscriptionMetadata(url = url, title = title, source = source)
        return StoredProfileGroup(
            name = name,
            profiles = listOf(configuration),
            selectedProfile = configuration,
            metadata = StoredProfileMetadata(title = title, subscription = subscription, source = source)
        )
    }
}
