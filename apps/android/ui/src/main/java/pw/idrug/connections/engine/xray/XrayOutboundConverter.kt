package pw.idrug.connections.engine.xray

import kotlinx.serialization.json.*
import libXray.LibXray
import pw.idrug.connections.engine.data.model.ProxyConfiguration

/** Same share-link conversion for production connections and traffic probes. */
internal object XrayOutboundConverter {
    fun convert(configuration: ProxyConfiguration): JsonObject {
        val request = buildJsonObject {
            put("apiVersion", 3)
            put("method", "convertShareLinksToXrayJson")
            putJsonObject("payload") { put("text", configuration.toXrayShareLink()) }
        }.toString()
        require(request.toByteArray().size <= 16 * 1024 * 1024)
        val response = Json.parseToJsonElement(LibXray.invoke(request)).jsonObject
        check(response["success"]?.jsonPrimitive?.booleanOrNull == true) {
            "Unable to convert the proxy configuration"
        }
        return response["data"]?.jsonObject?.get("outbounds")?.jsonArray
            ?.firstOrNull()?.jsonObject ?: error("No usable proxy outbound")
    }
}
