package pw.idrug.connections.home

import pw.idrug.connections.connection.ProfileSource
import pw.idrug.connections.connection.AccountSubscriptionBlockReason
import pw.idrug.connections.connection.accountSubscriptionVisible
import pw.idrug.connections.connection.StoredProfileMetadata
import pw.idrug.connections.engine.data.model.LocationClassifier
import pw.idrug.connections.engine.data.model.LocationKind
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import java.util.Locale
import kotlinx.serialization.json.*

data class ConnectionVariantUi(
    val id: String,
    val profileName: String,
    val configuration: ProxyConfiguration,
    val transportLabel: String,
    val securityLabel: String,
    val selected: Boolean,
    val connected: Boolean
)

data class ConnectionLocationUi(
    val id: String,
    val profileName: String,
    val locationKey: String,
    val routingKey: String,
    val title: String,
    val emoji: String,
    val protocolLabel: String,
    val variants: List<ConnectionVariantUi>,
    val selectedVariantId: String,
    val deletable: Boolean,
    val selected: Boolean,
    val connected: Boolean,
    val deviceLimitBlocked: Boolean = false,
    val accountBlockReason: AccountSubscriptionBlockReason? = null,
    val locationKind: LocationKind = LocationKind.STANDARD
) {
    val isSmart: Boolean get() = locationKind.isSmart
    val blocked: Boolean get() = deviceLimitBlocked || accountBlockReason != null
    val selectedVariant: ConnectionVariantUi
        get() = variants.firstOrNull { it.id == selectedVariantId } ?: variants.first()
}

data class ProtocolSectionUi(
    /** The first member protocol for Smart; each location retains its actual protocol. */
    val protocol: OutboundProtocol,
    val title: String,
    val locations: List<ConnectionLocationUi>,
    val sectionKey: String = protocol.raw
)

/** A pending target is selected immediately, but never painted connected before verification. */
internal fun ConnectionLocationUi.withRuntimePresentation(
    displayConfigurationId: String?, activeConfigurationId: String?, verified: Boolean
): ConnectionLocationUi {
    val target = variants.firstOrNull { it.id == displayConfigurationId }
    val chosen = target?.id ?: selectedVariantId
    val updated = variants.map { it.copy(selected = it.id == chosen,
        connected = verified && it.id == activeConfigurationId) }
    return copy(variants = updated, selectedVariantId = chosen,
        selected = if (displayConfigurationId != null) target != null else selected,
        connected = updated.any { it.connected })
}

data class ExternalSubscriptionUi(
    val id: String,
    val title: String,
    val url: String,
    val updatedAt: Long,
    val lastRefreshFailureAt: Long? = null,
    val upload: Long? = null,
    val download: Long? = null,
    val total: Long? = null,
    val expire: Long? = null,
    val description: String? = null,
    val supportUrl: String? = null,
    val websiteUrl: String? = null,
    val announce: String? = null,
    val announceUrl: String? = null,
    val botUrl: String? = null,
    val protocolSections: List<ProtocolSectionUi>,
    val refreshing: Boolean = false,
    val error: String? = null
)

data class ConnectionCollectionsUi(
    val idrugSubscription: ExternalSubscriptionUi?,
    val idrugProtocolSections: List<ProtocolSectionUi>,
    val externalSubscriptions: List<ExternalSubscriptionUi>,
    val manualProtocolSections: List<ProtocolSectionUi>
) {
    val allProtocolSections: List<ProtocolSectionUi>
        get() = idrugProtocolSections + externalSubscriptions.flatMap { it.protocolSections } + manualProtocolSections
}

data class StoredProfileGroup(
    val name: String,
    val profiles: List<ProxyConfiguration>,
    val selectedProfile: ProxyConfiguration?,
    val deletable: Boolean = false,
    val metadata: StoredProfileMetadata? = null
) {
    val source: ProfileSource
        get() = metadata?.effectiveSource ?: ProfileSource.MANUAL
}

internal fun List<StoredProfileGroup>.visibleForAccount(
    accountId: String?,
    subscriptionUrl: String?
): List<StoredProfileGroup> = filter { group ->
    group.source != ProfileSource.IDRUG_ACCOUNT || accountSubscriptionVisible(
        group.metadata?.subscription?.url.orEmpty(), accountId, subscriptionUrl
    )
}

/** Selection changes only one location flag, not grouping, labels or variants. */
internal fun ConnectionCollectionsUi.withSelectedLocation(id: String?): ConnectionCollectionsUi {
    fun List<ProtocolSectionUi>.select(): List<ProtocolSectionUi> = map { section ->
        section.copy(locations = section.locations.map { location ->
            val selected = location.id == id
            if (location.selected == selected) location else location.copy(selected = selected)
        })
    }
    return copy(
        idrugProtocolSections = idrugProtocolSections.select(),
        externalSubscriptions = externalSubscriptions.map { it.copy(protocolSections = it.protocolSections.select()) },
        manualProtocolSections = manualProtocolSections.select()
    )
}

fun buildConnectionCollections(
    groups: List<StoredProfileGroup>,
    selectedLocationId: String?,
    runningProfileName: String?,
    activeConfigurationId: String?,
    refreshingSubscriptionIds: Set<String>,
    locale: Locale
): ConnectionCollectionsUi {
    val idrugGroups = groups.filter { it.source == ProfileSource.IDRUG_ACCOUNT }
    val manualGroups = groups.filter { it.source == ProfileSource.MANUAL }
    val external = groups
        .filter { it.source == ProfileSource.EXTERNAL_SUBSCRIPTION && it.metadata?.subscription != null }
        .map { group ->
            val subscription = group.metadata?.subscription!!
            ExternalSubscriptionUi(
                id = group.name,
                title = subscription.title,
                url = subscription.url,
                updatedAt = subscription.updatedAt,
                lastRefreshFailureAt = subscription.lastRefreshFailureAt,
                upload = subscription.upload,
                download = subscription.download,
                total = subscription.total,
                expire = subscription.expire,
                description = subscription.description,
                supportUrl = subscription.supportUrl,
                websiteUrl = subscription.websiteUrl,
                announce = subscription.announce,
                announceUrl = subscription.announceUrl,
                botUrl = subscription.botUrl,
                protocolSections = groupLocations(
                    groups = listOf(group),
                    selectedLocationId = selectedLocationId,
                    runningProfileName = runningProfileName,
                    activeConfigurationId = activeConfigurationId,
                    locale = locale
                ),
                refreshing = group.name in refreshingSubscriptionIds
            )
        }
    return ConnectionCollectionsUi(
        idrugSubscription = idrugGroups.firstNotNullOfOrNull { group ->
            group.metadata?.subscription?.let { subscription ->
                ExternalSubscriptionUi(
                    id = group.name,
                    title = subscription.title,
                    url = subscription.url,
                    updatedAt = subscription.updatedAt,
                lastRefreshFailureAt = subscription.lastRefreshFailureAt,
                    upload = subscription.upload,
                    download = subscription.download,
                    total = subscription.total,
                    expire = subscription.expire,
                    description = subscription.description,
                    supportUrl = subscription.supportUrl,
                    websiteUrl = subscription.websiteUrl,
                    announce = subscription.announce,
                    announceUrl = subscription.announceUrl,
                    botUrl = subscription.botUrl,
                    protocolSections = emptyList()
                )
            }
        },
        idrugProtocolSections = groupLocations(
            groups = idrugGroups,
            selectedLocationId = selectedLocationId,
            runningProfileName = runningProfileName,
            activeConfigurationId = activeConfigurationId,
            locale = locale
        ),
        externalSubscriptions = external,
        manualProtocolSections = groupLocations(
            groups = manualGroups,
            selectedLocationId = selectedLocationId,
            runningProfileName = runningProfileName,
            activeConfigurationId = activeConfigurationId,
            locale = locale
        )
    )
}

fun groupLocations(
    groups: List<StoredProfileGroup>,
    selectedLocationId: String?,
    runningProfileName: String?,
    activeConfigurationId: String?,
    locale: Locale
): List<ProtocolSectionUi> {
    val allLocations = groups.flatMap { group ->
        group.profiles
            .map { profile ->
                val smart = LocationClassifier.kind(profile).isSmart
                val place = if (smart) {
                    resolveSmartPlace(profile.name)
                } else {
                    resolvePlace(profile.name, profile.serverAddress, locale)
                }
                val stableKey = profile.routingLocationKey
                    ?.takeIf(String::isNotBlank)
                    ?: place.key
                // Primary and reserve Smart routes are separate user choices even though they
                // share the same server-managed routing capability.
                val stablePlace = place.copy(
                    key = if (smart || profile.fullProfile != null) "$stableKey-${profile.id}" else stableKey
                )
                profile to stablePlace
            }
            .groupBy { (profile, place) -> profile.outboundProtocol to place.key }
            .flatMap { (protocolAndPlaceKey, profilePlaces) ->
                val protocol = protocolAndPlaceKey.first
                val place = profilePlaces.first().second
                val profiles = profilePlaces.map { it.first }
                val transportCount = profiles.map { transportIdentity(it.transport) }.distinct().size

                // A location tile is allowed to contain variants only when every profile is the
                // same named place on a different transport. Duplicate profiles on one transport
                // are distinct endpoints and must stay distinct tiles.
                if (profiles.size == 1 || transportCount == profiles.size) {
                    listOf(LocationProfileGroup(protocol, place, profiles))
                } else {
                    profiles.map { profile ->
                        LocationProfileGroup(
                            protocol = protocol,
                            place = place.copy(key = "${place.key}-${profile.id}"),
                            profiles = listOf(profile)
                        )
                    }
                }
            }
            .map { locationGroup ->
                val protocol = locationGroup.protocol
                val place = locationGroup.place
                val profiles = locationGroup.profiles
                val locationKey = "${protocol.raw}:${place.key}"
                val locationId = "${group.name}::$locationKey"
                val selectedProfile = group.selectedProfile
                val variants = profiles
                    .map { profile ->
                        ConnectionVariantUi(
                            id = profile.id.toString(),
                            profileName = group.name,
                            configuration = profile,
                            transportLabel = profile.fullProfile?.let { full ->
                                if (full.automatic) (if (locale.language == "ru") "Автовыбор" else "Auto")
                                else transportLabel(full.xray["outbounds"]!!.jsonArray.first().jsonObject["streamSettings"]
                                    ?.jsonObject?.get("network")?.jsonPrimitive?.content ?: "tcp")
                            } ?: transportLabel(profile.transport),
                            securityLabel = securityLabel(profile),
                            selected = profile.id == selectedProfile?.id ||
                                selectedProfile?.let(profile::contentEquals) == true,
                            connected = group.name == runningProfileName &&
                                profile.id.toString() == activeConfigurationId
                        )
                    }
                val chosen = variants.firstOrNull { it.selected }
                    ?: variants.firstOrNull { it.connected }
                    ?: variants.first()
                ConnectionLocationUi(
                    id = locationId,
                    profileName = group.name,
                    locationKey = locationKey,
                    routingKey = "${group.name}::$locationKey",
                    title = place.title,
                    emoji = place.emoji,
                    protocolLabel = protocol.displayName,
                    variants = variants,
                    selectedVariantId = chosen.id,
                    deletable = group.deletable,
                    deviceLimitBlocked = group.metadata?.subscription?.deviceLimitBlocked == true,
                    accountBlockReason = group.metadata?.subscription?.accountBlockReason,
                    locationKind = LocationClassifier.kind(chosen.configuration),
                    selected = locationId == selectedLocationId,
                    connected = variants.any(ConnectionVariantUi::connected)
                )
            }
    }
    val smartLocations = allLocations.filter(ConnectionLocationUi::isSmart)
    val standardSections = allLocations.filterNot(ConnectionLocationUi::isSmart)
        .groupBy { location -> location.variants.first().configuration.outboundProtocol }
        .map { (protocol, locations) ->
            ProtocolSectionUi(
                protocol = protocol,
                title = protocol.displayName,
                locations = locations
            )
        }
        .sortedBy { protocolSortOrder(it.protocol) }
    return buildList {
        if (smartLocations.isNotEmpty()) add(ProtocolSectionUi(
            protocol = smartLocations.first().variants.first().configuration.outboundProtocol,
            title = "Smart", locations = smartLocations, sectionKey = "smart"
        ))
        addAll(standardSections)
    }
}

private data class Place(val key: String, val title: String, val emoji: String)

private data class LocationProfileGroup(
    val protocol: OutboundProtocol,
    val place: Place,
    val profiles: List<ProxyConfiguration>
)

internal fun resolveLocationKey(rawName: String, serverAddress: String): String =
    resolvePlace(rawName, serverAddress, Locale.ROOT).key

private fun resolveSmartPlace(rawName: String): Place {
    val source = rawName
        .substringBefore("| 🚀")
        .substringBefore("| iDrug")
        .trim()
    val title = source
        .replace(SMART_DECORATION, " ")
        .replace(TRANSPORT_WORDS, " ")
        .replace(PROTOCOL_WORDS, " ")
        .replace(SECURITY_WORDS, " ")
        .replace(Regex("\\s+"), " ")
        .trim(' ', '-', '_', '·', ':', '—', '|')
        .ifBlank { "Smart" }
    val emoji = when {
        "🛟" in source -> "🛟"
        "🧠" in source -> "🧠"
        else -> "🔀"
    }
    return Place("smart", title, emoji)
}

private fun resolvePlace(rawName: String, serverAddress: String, locale: Locale): Place {
    val source = rawName
        .substringBefore("| 🚀")
        .substringBefore("| iDrug")
        .trim()
    val emoji = FLAG_REGEX.find(source)?.value ?: "🌐"
    val cleaned = source
        .replace(FLAG_REGEX, " ")
        .replace(TRANSPORT_WORDS, " ")
        .replace(PROTOCOL_WORDS, " ")
        .replace(SECURITY_WORDS, " ")
        .replace(Regex("[·:—|]+"), " ")
        .replace(Regex("\\s+"), " ")
        .trim(' ', '-', '_')
        .takeIf(String::isNotBlank)
        ?: serverAddress

    // Localize only a bare country name (or a flag-only label). A city, provider, number,
    // endpoint label, or any other suffix is part of the location identity and must survive.
    val normalizedName = cleaned.lowercase(Locale.ROOT)
    val exactCountry = COUNTRY_PLACES.firstOrNull { country ->
        normalizedName == country.key ||
            normalizedName == country.ru.lowercase(Locale.ROOT) ||
            normalizedName == country.en.lowercase(Locale.ROOT)
    } ?: COUNTRY_PLACES.firstOrNull { country ->
        source.replace(FLAG_REGEX, "").isBlank() && emoji == country.emoji
    }
    if (exactCountry != null) {
        val russian = locale.language.equals("ru", ignoreCase = true)
        return Place(
            exactCountry.key,
            if (russian) exactCountry.ru else exactCountry.en,
            exactCountry.emoji
        )
    }

    val key = cleaned.lowercase(Locale.ROOT).replace(Regex("[^a-z0-9а-яё]+"), "-")
        .trim('-')
        .ifBlank { serverAddress.lowercase(Locale.ROOT) }
    return Place(key, cleaned, emoji)
}

private fun transportIdentity(transport: String): String = when (transport.lowercase(Locale.ROOT)) {
    "raw" -> "tcp"
    "splithttp" -> "xhttp"
    "websocket" -> "ws"
    else -> transport.lowercase(Locale.ROOT)
}

private data class CountryPlace(
    val key: String,
    val ru: String,
    val en: String,
    val emoji: String,
    val aliases: List<String>
)

private val COUNTRY_PLACES = listOf(
    CountryPlace("germany", "Германия", "Germany", "🇩🇪", listOf("germany", "deutsch", "герман", "frankfurt", "berlin", "🇩🇪")),
    CountryPlace("finland", "Финляндия", "Finland", "🇫🇮", listOf("finland", "финлянд", "helsinki", "хельсин", "🇫🇮")),
    CountryPlace("netherlands", "Нидерланды", "Netherlands", "🇳🇱", listOf("netherlands", "holland", "нидерланд", "amsterdam", "🇳🇱")),
    CountryPlace("sweden", "Швеция", "Sweden", "🇸🇪", listOf("sweden", "швец", "stockholm", "🇸🇪")),
    CountryPlace("france", "Франция", "France", "🇫🇷", listOf("france", "франц", "paris", "🇫🇷")),
    CountryPlace("poland", "Польша", "Poland", "🇵🇱", listOf("poland", "польш", "warsaw", "🇵🇱")),
    CountryPlace("uk", "Великобритания", "United Kingdom", "🇬🇧", listOf("united kingdom", "britain", "london", "великобрит", "англи", "🇬🇧")),
    CountryPlace("usa", "США", "United States", "🇺🇸", listOf("united states", "usa", "america", "сша", "new york", "🇺🇸")),
    CountryPlace("turkey", "Турция", "Türkiye", "🇹🇷", listOf("turkey", "türkiye", "турц", "istanbul", "🇹🇷")),
    CountryPlace("kazakhstan", "Казахстан", "Kazakhstan", "🇰🇿", listOf("kazakhstan", "казахстан", "almaty", "🇰🇿")),
    CountryPlace("russia", "Россия", "Russia", "🇷🇺", listOf("russia", "росси", "moscow", "москв", "🇷🇺"))
)

private fun transportLabel(transport: String): String = when (transport.lowercase(Locale.ROOT)) {
    "xhttp", "splithttp" -> "XHTTP"
    "tcp", "raw" -> "TCP"
    "ws", "websocket" -> "WebSocket"
    "httpupgrade" -> "HTTP Upgrade"
    "grpc" -> "gRPC"
    else -> transport.uppercase(Locale.ROOT)
}

private fun securityLabel(profile: ProxyConfiguration): String = when {
    profile.reality != null || profile.security.equals("reality", true) -> "Reality"
    profile.tls != null || profile.trojanTls != null || profile.security.equals("tls", true) -> "TLS"
    else -> ""
}

private fun protocolSortOrder(protocol: OutboundProtocol): Int = when (protocol) {
    OutboundProtocol.VLESS -> 0
    OutboundProtocol.TROJAN -> 1
    OutboundProtocol.SHADOWSOCKS -> 2
    OutboundProtocol.SOCKS5 -> 3
    OutboundProtocol.NAIVE_HTTP11, OutboundProtocol.NAIVE_HTTP2 -> 4
    OutboundProtocol.AMNEZIA_WG -> 0
}

private val FLAG_REGEX = Regex("[\\x{1F1E6}-\\x{1F1FF}]{2}")
private val SMART_DECORATION = Regex("[🧠🔀🛟]")
private val TRANSPORT_WORDS = Regex("(?i)\\b(xhttp|split\\s*http|tcp|websocket|ws|grpc|http\\s*upgrade)\\b")
private val PROTOCOL_WORDS = Regex("(?i)\\b(vless|trojan|shadowsocks|socks5|https?|amneziawg|awg)\\b")
private val SECURITY_WORDS = Regex("(?i)\\b(reality|tls|xtls|vision)\\b")
