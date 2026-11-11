package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.connection.AppRoutingMode
import pw.idrug.connections.connection.AppRoutingSettings

class AppRoutingEditorStateTest {
    @Test
    fun `route change starts with destination settings instead of previous frame`() {
        val cachedApps = listOf(
            InstalledAppModel("com.example.alpha", "Alpha", null),
            InstalledAppModel("com.example.beta", "Beta", null)
        )
        val nextRoute = initialRoutingEditorState(
            locationId = "route-b",
            locationTitle = "Route B",
            routing = AppRoutingSettings(
                mode = AppRoutingMode.EXCEPT_SELECTED,
                selectedApplications = listOf("com.example.beta")
            ),
            cachedApps = cachedApps
        )

        assertEquals("route-b", nextRoute.locationId)
        assertEquals(AppRoutingMode.EXCEPT_SELECTED, nextRoute.mode)
        assertEquals(setOf("com.example.beta"), nextRoute.selectedPackages)
        assertEquals(cachedApps, nextRoute.apps)
        assertFalse(nextRoute.loading)
    }

    @Test
    fun `uncached app scan keeps correct routing while showing loading state`() {
        val state = initialRoutingEditorState(
            locationId = "route-c",
            locationTitle = "Route C",
            routing = AppRoutingSettings(
                mode = AppRoutingMode.ONLY_SELECTED,
                selectedApplications = listOf("com.example.alpha")
            ),
            cachedApps = null
        )

        assertEquals(AppRoutingMode.ONLY_SELECTED, state.mode)
        assertEquals(setOf("com.example.alpha"), state.selectedPackages)
        assertTrue(state.apps.isEmpty())
        assertTrue(state.loading)
    }

    @Test
    fun `bypass preset adds installed recommendations and activates except mode`() {
        val state = AppRoutingEditorState(
            locationId = "route",
            locationTitle = "Route",
            loading = false,
            apps = listOf(
                InstalledAppModel("ru.yandex.searchplugin", "Yandex", null),
                InstalledAppModel("ru.ozon.app.android", "Ozon", null),
                InstalledAppModel("com.example.keep", "Keep", null)
            ),
            mode = AppRoutingMode.EXCEPT_SELECTED,
            selectedPackages = setOf("com.example.manual")
        )

        val result = state.withBypassPreset(AppBypassPreset.ALL_RECOMMENDED)

        assertEquals(
            setOf(
                "com.example.manual",
                "ru.yandex.searchplugin",
                "ru.ozon.app.android"
            ),
            result.selectedPackages
        )
        assertEquals(AppRoutingMode.EXCEPT_SELECTED, result.mode)
    }

    @Test
    fun `bypass preset can be applied immediately from selected-only mode`() {
        val state = AppRoutingEditorState(
            locationId = "route",
            locationTitle = "Route",
            loading = false,
            apps = listOf(InstalledAppModel("ru.yandex.searchplugin", "Yandex", null)),
            mode = AppRoutingMode.ONLY_SELECTED,
            selectedPackages = setOf("com.example.vpn")
        )

        val result = state.withBypassPreset(AppBypassPreset.ALL_RECOMMENDED)

        assertEquals(AppRoutingMode.EXCEPT_SELECTED, result.mode)
        assertEquals(
            setOf("ru.yandex.searchplugin"),
            result.selectedPackages
        )
    }
}
