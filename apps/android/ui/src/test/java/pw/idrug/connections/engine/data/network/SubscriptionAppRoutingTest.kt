package pw.idrug.connections.engine.data.network

import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.connection.*
import pw.idrug.connections.home.InstalledAppModel
import pw.idrug.connections.home.initialRoutingEditorState
import pw.idrug.connections.home.withSelection
import pw.idrug.connections.home.AppRoutingEditorState
import pw.idrug.connections.home.togglePackage
import java.net.URL

class SubscriptionAppRoutingTest {
    private val url = URL("https://idrug.pw/api/v1/users/7/sub")
    private val scope = SubscriptionFetcher.RequestScope()
    private fun parse(list: String?, enable: String? = "1", mode: String? = "bypass") =
        SubscriptionFetcher.subscriptionAppExclusions(url, scope, enable, mode, list)

    @Test fun exactPackagesReachAndroidDisallowedList() {
        val packages = parse("ru.ozon.app.android, com.avito.android,ru.ozon.app.android")
        val actual = resolveAppRouting(null, packages).toApplicationRoutingSelection()
        assertTrue(actual.allowed.isEmpty())
        assertEquals(listOf("com.avito.android", "ru.ozon.app.android"), actual.disallowed)
    }

    @Test fun missingDisabledOrMalformedPolicyDoesNotExcludeApps() {
        assertNull(parse(null)); assertNull(parse("ru.one", "0"))
        assertNull(parse("ru.one", mode = "include"))
        listOf("ru.*", "com.valid,ru.bad/id", "com.valid,", "android",
            "x".repeat(9000), List(257) { "ru.app" }.joinToString(",")).forEach { assertNull(parse(it)) }
        assertEquals(emptyList<String>(), parse(""))
        assertTrue(resolveAppRouting(null, null).toApplicationRoutingSelection().disallowed.isEmpty())
    }

    @Test fun refreshReplacesAutomaticPackagesAndPreservesManualModes() {
        val old = resolveAppRouting(null, listOf("ru.old"))
        val fromDisk = kotlinx.serialization.json.Json.decodeFromString(
            AppRoutingSettings.serializer(), kotlinx.serialization.json.Json.encodeToString(AppRoutingSettings.serializer(), old))
        assertEquals(listOf("ru.new"), resolveAppRouting(fromDisk, listOf("ru.new")).selectedApplications)
        assertTrue(resolveAppRouting(fromDisk, null).toApplicationRoutingSelection().disallowed.isEmpty())
        for (manual in listOf(AppRoutingSettings(), AppRoutingSettings(AppRoutingMode.EXCEPT_SELECTED, listOf("com.custom")),
            AppRoutingSettings(AppRoutingMode.ONLY_SELECTED, listOf("com.custom")))) {
            assertEquals(manual, resolveAppRouting(manual, listOf("ru.new")))
        }
    }

    @Test fun oneAppCanReturnToVpnWhileSubscriptionKeepsManagingAllOthers() {
        val packages = listOf("ru.bank", "ru.shop")
        val defaults = resolveAppRouting(null, packages)
        assertEquals(packages, defaults.toApplicationRoutingSelection().disallowed)
        val editor = AppRoutingEditorState("route", "Apps", loading = false, mode = defaults.mode,
            subscriptionPackages = packages.toSet(), selectedPackages = packages.toSet())
        val changed = editor.togglePackage("ru.bank")
        assertEquals(setOf("ru.bank"), changed.keepInVpn)
        assertEquals(setOf("ru.shop"), changed.selectedPackages)
        val stored = AppRoutingSettings(mode = changed.mode, keepInVpn = changed.keepInVpn.sorted())
        val json = kotlinx.serialization.json.Json
        val restored = json.decodeFromString(AppRoutingSettings.serializer(), json.encodeToString(AppRoutingSettings.serializer(), stored))
        assertEquals(listOf("ru.new"), resolveAppRouting(restored, listOf("ru.bank", "ru.new")).toApplicationRoutingSelection().disallowed)
        val disabled = resolveAppRouting(restored, null)
        assertTrue(disabled.toApplicationRoutingSelection().disallowed.isEmpty())
        assertEquals(listOf("ru.shop"), resolveAppRouting(disabled, packages).toApplicationRoutingSelection().disallowed)
        assertEquals(packages.toSet(), changed.togglePackage("ru.bank").selectedPackages)
        val manual = changed.togglePackage("com.unlisted")
        assertEquals(setOf("ru.shop", "com.unlisted"), manual.selectedPackages)
        val saved = stored.copy(extraExclusions = manual.extraExclusions.toList())
        val refreshed = resolveAppRouting(saved, listOf("ru.bank", "ru.new"))
        assertEquals(setOf("ru.new", "com.unlisted"), refreshed.toApplicationRoutingSelection().disallowed.toSet())
        assertEquals(listOf("com.unlisted"), resolveAppRouting(saved, null).toApplicationRoutingSelection().disallowed)
        assertEquals(changed, manual.togglePackage("com.unlisted"))
    }

    @Test fun fullInstalledListStartsWithSubscriptionExclusionsChecked() {
        val apps = listOf(InstalledAppModel("ru.shop", "Shop", null), InstalledAppModel("com.game", "Game", null))
        val defaults = listOf("ru.shop", "ru.not.installed")
        val routing = resolveAppRouting(null, defaults)
        val editor = initialRoutingEditorState("route", "Apps", routing, apps)
            .copy(subscriptionPackages = defaults.toSet())
        assertEquals(apps, editor.visibleApps)
        assertEquals(listOf(apps.first()), editor.copy(showSelectedOnly = true).visibleApps)
        assertEquals(listOf(apps.last()), editor.copy(searchQuery = "game").visibleApps)
        val changed = editor.withSelection(setOf("com.game", "ru.not.installed"))
        assertEquals(setOf("ru.shop"), changed.keepInVpn)
        assertEquals(setOf("com.game"), changed.extraExclusions)
        assertEquals(listOf(apps.last()), changed.copy(showSelectedOnly = true).visibleApps)
    }

    @Test fun foreignSubscriptionCannotChangeAndroidUidRouting() {
        listOf("https://elsewhere.test/api/v1/sub", "https://idrug.pw.example/api/v1/sub",
            "https://idrug.pw:8000/api/v1/sub", "https://idrug.pw/other", "http://idrug.pw/api/v1/sub").forEach {
            assertNull(SubscriptionFetcher.subscriptionAppExclusions(URL(it),scope,"1","bypass","ru.one"))
        }
        assertNull(SubscriptionFetcher.subscriptionAppExclusions(url, scope.afterRedirect(url, URL("https://elsewhere.test")), "1","bypass","ru.one"))
    }
}
