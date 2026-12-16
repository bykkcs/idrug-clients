package pw.idrug.connections.engine.data.network

import java.security.MessageDigest

/**
 * Complete privacy profile for one subscription request.
 *
 * Device headers and the User-Agent are produced together so a substituted or disabled HWID can
 * never accidentally be paired with the real device model through another header.
 */
data class SubscriptionRequestIdentity(
    val userAgent: String,
    val crossOriginUserAgent: String,
    /**
     * Opaque cache partition. It changes when the identity mode, identity value, or persisted
     * identity epoch changes, without writing the raw HWID to subscription metadata.
     */
    val validatorRevision: String,
    val hwid: String? = null,
    val deviceOs: String? = null,
    val osVersion: String? = null,
    val deviceModel: String? = null
)

internal object SubscriptionRequestIdentityFactory {
    private data class SubstituteDevice(
        val model: String,
        val osVersion: String
    )

    private val substituteDevices = listOf(
        SubstituteDevice("Google Pixel 8", "14"),
        SubstituteDevice("Google Pixel 8 Pro", "15"),
        SubstituteDevice("Google Pixel 9", "16"),
        SubstituteDevice("Google Pixel 9 Pro", "16"),
        SubstituteDevice("Google Pixel 9 Pro XL", "16"),
        SubstituteDevice("Samsung SM-S921B", "14"),
        SubstituteDevice("Samsung SM-S926B", "15"),
        SubstituteDevice("Samsung SM-S928B", "15"),
        SubstituteDevice("Samsung SM-S931B", "15"),
        SubstituteDevice("Samsung SM-S936B", "15"),
        SubstituteDevice("OnePlus CPH2581", "14"),
        SubstituteDevice("OnePlus CPH2663", "15"),
        SubstituteDevice("Xiaomi 2407FPN8EG", "15"),
        SubstituteDevice("Sony XQ-EC54", "15"),
        SubstituteDevice("ASUS ASUS_AI2401", "15"),
        SubstituteDevice("Nothing A059", "15")
    )

    fun disabled(
        appVersion: String,
        revision: Long = 0
    ): SubscriptionRequestIdentity {
        val safeVersion = safeHeaderValue(appVersion)
        val userAgent = "iDrugConnections/$safeVersion (Android; private)"
        return identity(
            mode = "disabled",
            revision = revision,
            userAgent = userAgent,
            crossOriginUserAgent = userAgent
        )
    }

    fun real(
        appVersion: String,
        hwid: String,
        osVersion: String,
        deviceManufacturer: String,
        deviceModel: String,
        revision: Long = 0
    ): SubscriptionRequestIdentity {
        val safeVersion = safeHeaderValue(appVersion)
        val safeOsVersion = safeHeaderValue(osVersion, fallback = "unknown")
        val manufacturer = safeHeaderValue(deviceManufacturer, fallback = "")
        val model = safeHeaderValue(deviceModel, fallback = "Android device")
        val safeModel = if (
            manufacturer.isBlank() ||
            model.startsWith(manufacturer, ignoreCase = true)
        ) {
            model
        } else {
            "$manufacturer $model"
        }
        return identity(
            mode = "device",
            revision = revision,
            userAgent = "iDrugConnections/$safeVersion (Android $safeOsVersion; $safeModel)",
            crossOriginUserAgent = "iDrugConnections/$safeVersion (Android; private)",
            hwid = hwid,
            deviceOs = "Android",
            osVersion = safeOsVersion,
            deviceModel = safeModel
        )
    }

    fun substitute(
        appVersion: String,
        hwid: String,
        revision: Long = 0
    ): SubscriptionRequestIdentity {
        val safeVersion = safeHeaderValue(appVersion)
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(hwid.toByteArray(Charsets.UTF_8))
        val bucket = ((digest[0].toInt() and 0xff) shl 8) or
            (digest[1].toInt() and 0xff)
        val device = substituteDevices[bucket % substituteDevices.size]
        return identity(
            mode = "substitute",
            revision = revision,
            userAgent = "iDrugConnections/$safeVersion " +
                "(Android ${device.osVersion}; ${device.model})",
            crossOriginUserAgent = "iDrugConnections/$safeVersion (Android; private)",
            hwid = hwid,
            deviceOs = "Android",
            osVersion = device.osVersion,
            deviceModel = device.model
        )
    }

    private fun identity(
        mode: String,
        revision: Long,
        userAgent: String,
        crossOriginUserAgent: String,
        hwid: String? = null,
        deviceOs: String? = null,
        osVersion: String? = null,
        deviceModel: String? = null
    ): SubscriptionRequestIdentity {
        val validatorRevision = MessageDigest.getInstance("SHA-256")
            .digest(
                listOf(
                    IDENTITY_REVISION_VERSION,
                    mode,
                    revision.toString(),
                    userAgent,
                    hwid.orEmpty(),
                    deviceOs.orEmpty(),
                    osVersion.orEmpty(),
                    deviceModel.orEmpty()
                ).joinToString(separator = "\u0000").toByteArray(Charsets.UTF_8)
            )
            .joinToString(separator = "") { byte -> "%02x".format(byte) }
        return SubscriptionRequestIdentity(
            userAgent = userAgent,
            crossOriginUserAgent = crossOriginUserAgent,
            validatorRevision = validatorRevision,
            hwid = hwid,
            deviceOs = deviceOs,
            osVersion = osVersion,
            deviceModel = deviceModel
        )
    }

    private fun safeHeaderValue(
        value: String,
        fallback: String = "unknown"
    ): String = value
        .trim()
        .map { character ->
            if (character.code in 0x21..0x7E || character == ' ') character else '_'
        }
        .joinToString("")
        .take(MAX_HEADER_VALUE_LENGTH)
        .ifBlank { fallback }

    private const val MAX_HEADER_VALUE_LENGTH = 96
    // Cache validators also scope the locally parsed representation. Bump this
    // whenever a parser fix must re-read an otherwise unchanged HTTP payload.
    private const val IDENTITY_REVISION_VERSION =
        "subscription-identity-v7-app-exclusions"
}
