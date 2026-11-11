package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AppBypassRecommendationsTest {
    private val installed = listOf(
        "ru.yandex.searchplugin",
        "com.yandex.browser",
        "ru.ozon.app.android",
        "com.wildberries.ru",
        "com.vkontakte.android",
        "ru.sberbankmobile",
        "ru.independent.service",
        "com.example.unrelated"
    )

    @Test
    fun `all preset returns only known installed services`() {
        assertEquals(
            installed.dropLast(1).toSet(),
            AppBypassRecommendations.packagesForPreset(
                installed,
                AppBypassPreset.ALL_RECOMMENDED
            )
        )
    }

    @Test
    fun `category presets can overlap without selecting unrelated apps`() {
        assertEquals(
            setOf("ru.yandex.searchplugin", "com.yandex.browser"),
            AppBypassRecommendations.packagesForPreset(installed, AppBypassPreset.YANDEX)
        )
        assertEquals(
            setOf("ru.ozon.app.android", "com.wildberries.ru"),
            AppBypassRecommendations.packagesForPreset(
                installed,
                AppBypassPreset.MARKETPLACES
            )
        )
        assertFalse(AppBypassRecommendations.isRecommended("com.example.unrelated"))
    }

    @Test
    fun `prefix matching includes product variants`() {
        assertTrue(AppBypassRecommendations.isRecommended("ru.yandex.yandexmaps.inhouse"))
        assertTrue(AppBypassRecommendations.isRecommended("ru.ozon.app.android.dev"))
    }

    @Test
    fun `all preset recommends any installed ru namespace without changing categories`() {
        assertTrue(AppBypassRecommendations.isRecommended("ru.independent.service"))
        assertTrue(
            "ru.independent.service" in AppBypassRecommendations.packagesForPreset(
                installed,
                AppBypassPreset.ALL_RECOMMENDED
            )
        )
        assertFalse(
            "ru.independent.service" in AppBypassRecommendations.packagesForPreset(
                installed,
                AppBypassPreset.EVERYDAY_SERVICES
            )
        )
    }
}
