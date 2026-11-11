package pw.idrug.connections.connection

import android.content.SharedPreferences
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.util.UUID

internal object AutoFailoverSettings {
    const val ENABLED = "autoFailoverEnabled"
    const val RESERVES = "autoFailoverReserves"

    fun reserves(prefs: SharedPreferences): List<String> = decode(prefs.getString(RESERVES, null))

    fun canRecover(prefs: SharedPreferences): Boolean = canRecover(
        prefs.getBoolean(ENABLED, false), reserves(prefs)
    )

    fun canRecover(enabled: Boolean, reserves: List<String>): Boolean =
        enabled && reserves.isNotEmpty()

    /** Cancelling recovery must not label an unverified successor as connected. */
    fun mustStopCancelledRecovery(
        canRecover: Boolean,
        checking: Boolean,
        holdingWithoutCore: Boolean
    ): Boolean = !canRecover && (checking || holdingWithoutCore)

    fun decode(raw: String?): List<String> = runCatching {
        (Json.parseToJsonElement(raw ?: "[]") as JsonArray).mapNotNull {
            it.jsonPrimitive.contentOrNull?.takeIf { id -> runCatching { UUID.fromString(id) }.isSuccess }
        }.distinct().take(100)
    }.getOrDefault(emptyList())

    fun encode(ids: List<String>): String = JsonArray(ids.distinct().take(100).map(::JsonPrimitive)).toString()
}
