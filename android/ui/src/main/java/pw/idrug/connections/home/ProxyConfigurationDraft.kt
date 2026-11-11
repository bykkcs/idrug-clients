package pw.idrug.connections.home

import pw.idrug.connections.engine.data.model.HttpUpgradeConfiguration
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.data.model.NaiveProtocol
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.RealityConfiguration
import pw.idrug.connections.engine.data.model.TlsConfiguration
import pw.idrug.connections.engine.data.model.TlsFingerprint
import pw.idrug.connections.engine.data.model.TlsVersion
import pw.idrug.connections.engine.data.model.WebSocketConfiguration
import pw.idrug.connections.engine.data.model.XHttpConfiguration
import pw.idrug.connections.engine.data.model.XHttpMode
import pw.idrug.connections.engine.protocol.grpc.GrpcConfiguration
import pw.idrug.connections.engine.util.base64UrlToByteArrayOrNull
import pw.idrug.connections.engine.util.hexToByteArrayOrNull
import pw.idrug.connections.engine.util.toBase64Url
import pw.idrug.connections.engine.util.toHex
import java.util.UUID

enum class ProxyConfigurationField {
    NAME,
    ADDRESS,
    PORT,
    UUID,
    REALITY_SNI,
    REALITY_PUBLIC_KEY,
    REALITY_SHORT_ID,
    TROJAN_PASSWORD,
    SHADOWSOCKS_METHOD,
    SHADOWSOCKS_PASSWORD,
    NAIVE_USERNAME,
    NAIVE_PASSWORD,
    AMNEZIA_WG_CONFIG
}

data class ProxyConfigurationDraft(
    val name: String,
    val address: String,
    val port: String,
    val uuid: String,
    val encryption: String,
    val flow: String,
    val outboundProtocol: OutboundProtocol,
    val transport: String,
    val security: String,
    val host: String,
    val path: String,
    val xhttpMode: XHttpMode,
    val grpcServiceName: String,
    val grpcAuthority: String,
    val sni: String,
    val fingerprint: TlsFingerprint,
    val realityPublicKey: String,
    val realityShortId: String,
    val alpn: String,
    val allowInsecure: Boolean,
    val minTlsVersion: TlsVersion?,
    val maxTlsVersion: TlsVersion?,
    val muxEnabled: Boolean,
    val xudpEnabled: Boolean,
    val ssMethod: String,
    val ssPassword: String,
    val socks5Username: String,
    val socks5Password: String,
    val naiveUsername: String,
    val naivePassword: String,
    val naiveProtocol: NaiveProtocol,
    val trojanPassword: String
) {
    fun validate(amneziaWgConfig: String? = null): Map<ProxyConfigurationField, String> {
        val errors = linkedMapOf<ProxyConfigurationField, String>()
        if (name.isBlank()) errors[ProxyConfigurationField.NAME] = "required"
        if (outboundProtocol == OutboundProtocol.AMNEZIA_WG) {
            when {
                amneziaWgConfig.isNullOrBlank() ->
                    errors[ProxyConfigurationField.AMNEZIA_WG_CONFIG] = "required"
                runCatching {
                    AmneziaWgConfigSupport.fromConfig(amneziaWgConfig, name.trim())
                }.isFailure -> errors[ProxyConfigurationField.AMNEZIA_WG_CONFIG] = "awg_config"
            }
            return errors
        }
        if (address.isBlank()) errors[ProxyConfigurationField.ADDRESS] = "required"
        val parsedPort = port.toIntOrNull()
        if (parsedPort == null || parsedPort !in 1..65535) {
            errors[ProxyConfigurationField.PORT] = "port"
        }
        if (outboundProtocol == OutboundProtocol.VLESS && runCatching { UUID.fromString(uuid) }.isFailure) {
            errors[ProxyConfigurationField.UUID] = "uuid"
        }
        if (outboundProtocol == OutboundProtocol.VLESS && security == "reality") {
            if (sni.isBlank()) errors[ProxyConfigurationField.REALITY_SNI] = "required"
            val publicKey = realityPublicKey.base64UrlToByteArrayOrNull()
            if (publicKey == null || publicKey.size != 32) {
                errors[ProxyConfigurationField.REALITY_PUBLIC_KEY] = "public_key"
            }
            if (realityShortId.isNotBlank()) {
                val shortId = realityShortId.hexToByteArrayOrNull()
                if (shortId == null || realityShortId.length % 2 != 0) {
                    errors[ProxyConfigurationField.REALITY_SHORT_ID] = "hex"
                }
            }
        }
        if (outboundProtocol == OutboundProtocol.TROJAN && trojanPassword.isBlank()) {
            errors[ProxyConfigurationField.TROJAN_PASSWORD] = "required"
        }
        if (outboundProtocol == OutboundProtocol.SHADOWSOCKS) {
            if (ssMethod.isBlank()) errors[ProxyConfigurationField.SHADOWSOCKS_METHOD] = "required"
            if (ssPassword.isBlank()) errors[ProxyConfigurationField.SHADOWSOCKS_PASSWORD] = "required"
        }
        if (outboundProtocol.isNaive) {
            if (naiveUsername.isBlank()) errors[ProxyConfigurationField.NAIVE_USERNAME] = "required"
            if (naivePassword.isBlank()) errors[ProxyConfigurationField.NAIVE_PASSWORD] = "required"
        }
        return errors
    }

    fun build(
        original: ProxyConfiguration,
        amneziaWgConfig: String? = null
    ): ProxyConfiguration {
        val errors = validate(amneziaWgConfig)
        require(errors.isEmpty()) { "Invalid proxy configuration" }
        if (outboundProtocol == OutboundProtocol.AMNEZIA_WG) {
            val parsed = AmneziaWgConfigSupport.fromConfig(
                raw = requireNotNull(amneziaWgConfig),
                explicitName = name.trim()
            )
            return parsed.copy(
                id = original.id,
                uuid = original.uuid,
                subscriptionId = original.subscriptionId,
                chain = original.chain,
                routingLocationKey = original.routingLocationKey
                    ?: resolveLocationKey(original.name, original.serverAddress),
                serverManagedRouting = original.serverManagedRouting
            )
        }
        val normalizedTransport = if (outboundProtocol == OutboundProtocol.VLESS) transport else "tcp"
        val normalizedSecurity = when (outboundProtocol) {
            OutboundProtocol.VLESS -> security
            OutboundProtocol.TROJAN -> "tls"
            else -> "none"
        }
        val tls = if (normalizedSecurity == "tls") {
            TlsConfiguration(
                serverName = sni.ifBlank { address },
                alpn = alpn.split(',').map(String::trim).filter(String::isNotBlank).takeIf { it.isNotEmpty() },
                allowInsecure = allowInsecure,
                fingerprint = fingerprint,
                minVersion = minTlsVersion,
                maxVersion = maxTlsVersion
            )
        } else {
            null
        }
        val reality = if (normalizedSecurity == "reality") {
            RealityConfiguration(
                serverName = sni,
                publicKey = realityPublicKey.base64UrlToByteArrayOrNull()!!,
                shortId = realityShortId.hexToByteArrayOrNull() ?: byteArrayOf(),
                fingerprint = fingerprint
            )
        } else {
            null
        }
        return original.copy(
            name = name.trim(),
            serverAddress = address.trim(),
            serverPort = port.toInt().toUShort(),
            uuid = if (outboundProtocol == OutboundProtocol.VLESS) UUID.fromString(uuid) else original.uuid,
            encryption = encryption.ifBlank { "none" },
            transport = normalizedTransport,
            flow = flow.ifBlank { null },
            security = normalizedSecurity,
            tls = tls,
            reality = reality,
            websocket = if (normalizedTransport == "ws") {
                (original.websocket ?: WebSocketConfiguration(host = address)).copy(
                    host = host.ifBlank { address },
                    path = path.ifBlank { "/" }
                )
            } else null,
            httpUpgrade = if (normalizedTransport == "httpupgrade") {
                (original.httpUpgrade ?: HttpUpgradeConfiguration(host = address)).copy(
                    host = host.ifBlank { address },
                    path = path.ifBlank { "/" }
                )
            } else null,
            xhttp = if (normalizedTransport == "xhttp") {
                (original.xhttp ?: XHttpConfiguration(host = address)).copy(
                    host = host.ifBlank { address },
                    path = path.ifBlank { "/" },
                    mode = xhttpMode
                )
            } else null,
            grpc = if (normalizedTransport == "grpc") {
                (original.grpc ?: GrpcConfiguration()).copy(
                    serviceName = grpcServiceName,
                    authority = grpcAuthority
                )
            } else null,
            muxEnabled = muxEnabled,
            xudpEnabled = xudpEnabled,
            outboundProtocol = outboundProtocol,
            ssMethod = ssMethod.ifBlank { null },
            ssPassword = ssPassword.ifBlank { null },
            socks5Username = socks5Username.ifBlank { null },
            socks5Password = socks5Password.ifBlank { null },
            naiveUsername = naiveUsername.ifBlank { null },
            naivePassword = naivePassword.ifBlank { null },
            naiveProtocol = if (outboundProtocol.isNaive) naiveProtocol else null,
            trojanPassword = trojanPassword.ifBlank { null },
            trojanTls = if (outboundProtocol == OutboundProtocol.TROJAN) tls ?: TlsConfiguration(address) else null,
            routingLocationKey = original.routingLocationKey
                ?: resolveLocationKey(original.name, original.serverAddress),
            serverManagedRouting = original.serverManagedRouting
        )
    }

    companion object {
        fun from(configuration: ProxyConfiguration): ProxyConfigurationDraft {
            val tls = configuration.tls ?: configuration.trojanTls
            val reality = configuration.reality
            return ProxyConfigurationDraft(
                name = configuration.name,
                address = configuration.serverAddress,
                port = configuration.serverPort.toString(),
                uuid = configuration.uuid.toString(),
                encryption = configuration.encryption,
                flow = configuration.flow.orEmpty(),
                outboundProtocol = configuration.outboundProtocol,
                transport = configuration.transport,
                security = configuration.security,
                host = configuration.websocket?.host
                    ?: configuration.httpUpgrade?.host
                    ?: configuration.xhttp?.host
                    ?: configuration.serverAddress,
                path = configuration.websocket?.path
                    ?: configuration.httpUpgrade?.path
                    ?: configuration.xhttp?.path
                    ?: "/",
                xhttpMode = configuration.xhttp?.mode ?: XHttpMode.AUTO,
                grpcServiceName = configuration.grpc?.serviceName.orEmpty(),
                grpcAuthority = configuration.grpc?.authority.orEmpty(),
                sni = reality?.serverName ?: tls?.serverName ?: configuration.serverAddress,
                fingerprint = reality?.fingerprint ?: tls?.fingerprint ?: TlsFingerprint.FIREFOX_148,
                realityPublicKey = reality?.publicKey?.toBase64Url().orEmpty(),
                realityShortId = reality?.shortId?.toHex().orEmpty(),
                alpn = tls?.alpn?.joinToString(",").orEmpty(),
                allowInsecure = tls?.allowInsecure ?: false,
                minTlsVersion = tls?.minVersion,
                maxTlsVersion = tls?.maxVersion,
                muxEnabled = configuration.muxEnabled,
                xudpEnabled = configuration.xudpEnabled,
                ssMethod = configuration.ssMethod.orEmpty(),
                ssPassword = configuration.ssPassword.orEmpty(),
                socks5Username = configuration.socks5Username.orEmpty(),
                socks5Password = configuration.socks5Password.orEmpty(),
                naiveUsername = configuration.naiveUsername.orEmpty(),
                naivePassword = configuration.naivePassword.orEmpty(),
                naiveProtocol = configuration.naiveProtocol ?: NaiveProtocol.HTTP2,
                trojanPassword = configuration.trojanPassword.orEmpty()
            )
        }
    }
}
