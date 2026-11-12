package pw.idrug.connections.engine.xray

import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class XrayProbeConfigurationTest {
    @Test fun probeUsesProductionOutboundWithoutDirectFallbackOrListener() {
        val options = XrayConfigurationOptions(-1, 1400, true, false, false, false, true, true, true, true)
        val source = Json.parseToJsonElement("""{"protocol":"vless","sendThrough":"display name","settings":{"vnext":[{"address":"example.test","port":443,"users":[{"id":"fixture-id","encryption":"none"}]}]},"streamSettings":{"network":"tcp","security":"reality","realitySettings":{"serverName":"example.test","fingerprint":"chrome","password":"fixture-key","privateKey":"server-only"}}}""").jsonObject
        val builder = XrayConfigurationBuilder()
        val probe = Json.parseToJsonElement(builder.buildProbe(source, options)).jsonObject
        val runtime = Json.parseToJsonElement(builder.buildLocalSocks(source, options, 10801, null)).jsonObject
        assertEquals(setOf("outbounds"), probe.keys)
        val outbound = probe.getValue("outbounds").jsonArray.single().jsonObject
        assertEquals(runtime.getValue("outbounds").jsonArray.first(), outbound)
        assertEquals("proxy", outbound.getValue("tag").jsonPrimitive.content)
        assertFalse(outbound.containsKey("sendThrough"))
        assertFalse(outbound.getValue("streamSettings").jsonObject.getValue("realitySettings").jsonObject.containsKey("privateKey"))
    }
}
