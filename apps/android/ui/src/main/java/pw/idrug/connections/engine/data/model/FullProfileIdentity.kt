package pw.idrug.connections.engine.data.model

import java.util.UUID
import kotlinx.serialization.json.*

/** Display labels are not globally unique. Scope full identities to their owning stored group. */
object FullProfileIdentity {
    private fun canonical(value: JsonElement): JsonElement = when (value) {
        is JsonObject -> JsonObject(value.toSortedMap().mapValues { canonical(it.value) })
        is JsonArray -> JsonArray(value.map(::canonical))
        is JsonPrimitive -> value
    }

    private fun endpoint(profile: ProxyConfiguration): String = profile.fullProfile?.xray
        ?.get("outbounds")?.jsonArray?.firstOrNull { it.jsonObject["protocol"]?.jsonPrimitive?.content == "vless" }
        ?.let { outbound -> canonical(buildJsonObject {
            val proxy = outbound.jsonObject
            put("settings", proxy.getValue("settings"))
            proxy["streamSettings"]?.let { put("streamSettings", it) }
        }).toString() } ?: "${profile.serverAddress}:${profile.serverPort}"

    private fun key(profile: ProxyConfiguration): String {
        val supplied = (profile.fullProfile?.xray?.get("meta") as? JsonObject)
            ?.get("profileId")?.jsonPrimitive?.contentOrNull
        require(supplied == null || (supplied.length in 1..256 && supplied.none { it.code < 32 }))
        return supplied?.let { "provider:$it:${profile.uuid}" } ?: "${profile.uuid}:${profile.name}"
    }

    fun assign(profiles: List<ProxyConfiguration>, namespace: String = ""): List<ProxyConfiguration> {
        val cohorts = profiles.filter { it.fullProfile != null }.groupBy(::key)
        return profiles.map { profile ->
            if (profile.fullProfile == null) profile else {
                val key = key(profile)
                val cohort = cohorts.getValue(key)
                val distinct = cohort.map { it.fullProfile!!.xray }.distinct()
                val endpoints = cohort.map(::endpoint).distinct()
                val discriminator = when {
                    distinct.size <= 1 -> ""
                    endpoints.size == distinct.size -> ":${endpoint(profile)}"
                    else -> ":${canonical(profile.fullProfile.xray)}"
                }
                val identity = "full-v2:$namespace:$key$discriminator"
                profile.copy(id = UUID.nameUUIDFromBytes(identity.toByteArray(Charsets.UTF_8)))
            }
        }.distinctBy { it.id }
    }

    /** Endpoint/policy refresh and migration can change IDs; only unambiguous fallbacks are safe. */
    fun selectedReplacement(profiles: List<ProxyConfiguration>, old: ProxyConfiguration?): ProxyConfiguration? {
        if (old == null) return null
        profiles.firstOrNull { it.id == old.id }?.let { return it }
        profiles.singleOrNull { it.contentEquals(old) }?.let { return it }
        if (old.fullProfile != null) {
            val candidates = profiles.filter { it.fullProfile != null && key(it) == key(old) }
            candidates.singleOrNull { endpoint(it) == endpoint(old) }?.let { return it }
            return candidates.singleOrNull()
        }
        return null
    }
}
