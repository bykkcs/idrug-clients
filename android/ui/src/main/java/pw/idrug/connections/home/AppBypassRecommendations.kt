package pw.idrug.connections.home

/**
 * Local, conservative presets for apps that commonly require a Russian exit.
 *
 * Matching uses package identifiers only. Labels are deliberately ignored so
 * unrelated apps cannot be suggested merely because their translated name
 * contains a brand word. The catalog never changes routing by itself.
 */
enum class AppBypassPreset {
    ALL_RECOMMENDED,
    YANDEX,
    MARKETPLACES,
    VK_MAIL,
    BANKS_PAYMENTS,
    EVERYDAY_SERVICES
}

internal object AppBypassRecommendations {
    private const val RUSSIAN_PACKAGE_PREFIX = "ru."

    private data class Rule(
        val packagePrefix: String,
        val presets: Set<AppBypassPreset>
    )

    private val rules = listOf(
        rule("ru.yandex.", AppBypassPreset.YANDEX),
        rule("com.yandex.", AppBypassPreset.YANDEX),
        rule("ru.kinopoisk", AppBypassPreset.YANDEX),

        rule("ru.ozon.", AppBypassPreset.MARKETPLACES),
        rule("com.wildberries.", AppBypassPreset.MARKETPLACES),
        rule("com.avito.", AppBypassPreset.MARKETPLACES),
        rule("ru.lamoda.", AppBypassPreset.MARKETPLACES),

        rule("com.vkontakte.", AppBypassPreset.VK_MAIL),
        rule("com.vk.", AppBypassPreset.VK_MAIL),
        rule("ru.vk.", AppBypassPreset.VK_MAIL),
        rule("ru.ok.", AppBypassPreset.VK_MAIL),
        rule("ru.mail.", AppBypassPreset.VK_MAIL),
        rule("com.mail.", AppBypassPreset.VK_MAIL),

        rule("ru.sberbank", AppBypassPreset.BANKS_PAYMENTS),
        rule("com.idamob.tinkoff.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.tinkoff.", AppBypassPreset.BANKS_PAYMENTS),
        rule("com.tinkoff.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.alfabank.", AppBypassPreset.BANKS_PAYMENTS),
        rule("com.alfabank.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.vtb24.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.gazprombank.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.rosbank.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.raiffeisen.", AppBypassPreset.BANKS_PAYMENTS),
        rule("ru.nspk.", AppBypassPreset.BANKS_PAYMENTS),

        rule("ru.gosuslugi.", AppBypassPreset.EVERYDAY_SERVICES),
        rule("ru.dublgis.", AppBypassPreset.EVERYDAY_SERVICES),
        rule("ru.rutube.", AppBypassPreset.EVERYDAY_SERVICES),
        rule("ru.mts.", AppBypassPreset.EVERYDAY_SERVICES),
        rule("ru.megafon.", AppBypassPreset.EVERYDAY_SERVICES),
        rule("ru.tele2.", AppBypassPreset.EVERYDAY_SERVICES),
        rule("com.logistic.sdek", AppBypassPreset.EVERYDAY_SERVICES)
    )

    fun packagesForPreset(
        packageNames: Iterable<String>,
        preset: AppBypassPreset
    ): Set<String> = packageNames
        .asSequence()
        .filter { packageName ->
            val matchesCatalogRule = rules.any { rule ->
                packageName.startsWith(rule.packagePrefix) &&
                    (preset == AppBypassPreset.ALL_RECOMMENDED || preset in rule.presets)
            }
            matchesCatalogRule ||
                (preset == AppBypassPreset.ALL_RECOMMENDED &&
                    packageName.startsWith(RUSSIAN_PACKAGE_PREFIX))
        }
        .toSet()

    fun isRecommended(packageName: String): Boolean =
        packageName.startsWith(RUSSIAN_PACKAGE_PREFIX) ||
            rules.any { packageName.startsWith(it.packagePrefix) }

    private fun rule(prefix: String, preset: AppBypassPreset) = Rule(
        packagePrefix = prefix,
        presets = setOf(preset)
    )
}
