package pw.idrug.connections.engine.data.network

import kotlinx.serialization.json.*
import pw.idrug.connections.engine.data.model.FullProxyProfile

/** Probe group members, never DIRECT, and never pretend the first member is the whole group. */
internal object FullProfileProbePlan {
    fun outbounds(profile: FullProxyProfile): List<JsonObject> {
        val outs = profile.xray.getValue("outbounds").jsonArray.map { it.jsonObject }
        val balancers = (profile.xray["routing"] as? JsonObject)?.get("balancers") as? JsonArray
        if (balancers.isNullOrEmpty()) return listOf(outs.first().also {
            require(it["protocol"]?.jsonPrimitive?.content == "vless")
        })
        require(balancers.size == 1)
        val prefixes = balancers.single().jsonObject.getValue("selector").jsonArray.map { it.jsonPrimitive.content }
        return outs.filter { o -> o["protocol"]?.jsonPrimitive?.content == "vless" &&
            prefixes.any(o.getValue("tag").jsonPrimitive.content::startsWith) }.also { require(it.isNotEmpty()) }
    }
}
