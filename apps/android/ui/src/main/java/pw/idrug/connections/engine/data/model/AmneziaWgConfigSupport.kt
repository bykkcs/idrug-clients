package pw.idrug.connections.engine.data.model

import org.amnezia.awg.config.Config
import org.amnezia.awg.config.BadConfigException
import java.io.ByteArrayInputStream
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.util.Base64
import java.util.UUID

/** Parsing and engine normalization for WireGuard/AmneziaWG quick configurations. */
object AmneziaWgConfigSupport {
    /** Runtime-only NAT persistence; preserve explicit values, including 0. */
    internal fun withBackgroundKeepalive(raw: String): String {
        requireSupportedSize(raw)
        val result = mutableListOf<String>()
        var peer = false
        var endpoint = false
        var keepalive = false
        fun finishPeer() {
            if (peer && endpoint && !keepalive) result += "PersistentKeepalive = 25"
        }
        raw.lineSequence().forEach { line ->
            val content = line.substringBefore('#').trim()
            if (content.startsWith('[') && content.endsWith(']')) {
                finishPeer()
                peer = content.equals("[Peer]", ignoreCase = true)
                endpoint = false
                keepalive = false
            } else if (peer) {
                val key = content.substringBefore('=').trim()
                if ('=' in content) {
                    if (key.equals("Endpoint", ignoreCase = true)) endpoint = true
                    if (key.equals("PersistentKeepalive", ignoreCase = true)) keepalive = true
                }
            }
            result += line
        }
        finishPeer()
        return result.joinToString("\n")
    }

    internal fun hasInternetRoute(raw: String): Boolean =
        parseForEngine(raw).peers.any { peer -> peer.allowedIps.any { it.mask == 0 } }

    /** Resolve bootstrap names on the physical network, never through a failed old VPN. */
    internal fun resolveEndpoints(raw: String, resolve: (String) -> String): String {
        requireSupportedSize(raw)
        val lines = Regex("(?im)^[ \\t]*endpoint[ \\t]*=[ \\t]*([^\\r\\n#]+)(?:#[^\\r\\n]*)?$")
        return lines.replace(raw) { match ->
            val endpoint = org.amnezia.awg.config.InetEndpoint.parse(match.groupValues[1].trim())
            val address = resolve(endpoint.host.removePrefix("[").removeSuffix("]"))
                .removePrefix("[").removeSuffix("]")
            require(address.isNotBlank() && !address.contains('\n') && !address.contains('\r'))
            "Endpoint = ${if (':' in address) "[$address]" else address}:${endpoint.port}"
        }
    }

    /** Mirrors the native userspace-settings ceiling and rejects oversized input before regex/parser work. */
    internal const val MAX_RAW_CONFIG_CHARS = 1 shl 20
    private val sectionRegex = Regex("(?im)^\\s*\\[(interface|device|peer)]\\s*$")
    private val interfaceRegex = Regex("(?im)^\\s*\\[interface]\\s*$")
    private val peerRegex = Regex("(?im)^\\s*\\[peer]\\s*$")
    private val privateKeyRegex = Regex("(?im)^\\s*privatekey\\s*=")
    private val awgAttributeRegex = Regex(
        "(?im)^\\s*(jc|jmin|jmax|s[1-4]|h[1-4]|i[1-5]|headerprotectionkey|" +
            "contentpaddingaddition|rekeyaftertime|rekeytimeout|rejectaftertime|" +
            "keepalivetimeout|maxhandshakeattempts|randomtrailers|disablecookies)\\s*="
    )
    private val nameCommentRegex = Regex("(?im)^\\s*#\\s*name\\s*=\\s*(.+?)\\s*$")
    private val endpointRegex = Regex("(?im)^\\s*endpoint\\s*=\\s*(.+?)\\s*(?:#.*)?$")
    private val keyLineRegex = Regex(
        "(?im)^(\\s*)(privatekey|publickey|presharedkey|headerprotectionkey)(\\s*=\\s*)([0-9a-f]{64})(\\s*(?:#.*)?)$"
    )
    private val booleanLineRegex = Regex(
        "(?im)^(\\s*)(randomtrailers|disablecookies)(\\s*=\\s*)([^#\\s]+)(\\s*(?:#.*)?)$"
    )

    val schemes = listOf("amneziawg://", "awg://", "wireguard://", "wg://")

    /** Raw `.conf` shape. Explicit URL schemes are validated separately. */
    fun looksLikeConfig(text: String): Boolean =
        interfaceRegex.containsMatchIn(text) &&
            peerRegex.containsMatchIn(text) &&
            privateKeyRegex.containsMatchIn(text)

    fun looksLikeAmneziaConfig(text: String): Boolean =
        looksLikeConfig(text) && awgAttributeRegex.containsMatchIn(text)

    fun fromUrl(url: String): ProxyConfiguration {
        val prefix = schemes.firstOrNull { url.startsWith(it, ignoreCase = true) }
            ?: throw ProxyError.InvalidUrl("Unsupported WireGuard URL scheme")
        val withoutScheme = url.substring(prefix.length)
        val hash = withoutScheme.lastIndexOf('#')
        val encoded = if (hash >= 0) withoutScheme.substring(0, hash) else withoutScheme
        val name = if (hash >= 0) {
            URLDecoder.decode(withoutScheme.substring(hash + 1).replace("+", "%2B"), "UTF-8")
        } else null
        val config = decodeBase64Url(encoded)
            ?: throw ProxyError.InvalidUrl("Invalid AmneziaWG configuration encoding")
        return fromConfig(config, name)
    }

    fun fromConfig(raw: String, explicitName: String? = null): ProxyConfiguration {
        requireSupportedSize(raw)
        val canonical = canonicalize(raw)
        if (!looksLikeConfig(canonical)) {
            throw ProxyError.InvalidUrl("AmneziaWG configuration must contain [Interface], PrivateKey and [Peer]")
        }
        requirePrivateKeyInInterface(canonical)
        val parsed = parseForEngine(canonical)
        if (parsed.peers.isEmpty()) throw ProxyError.InvalidUrl("AmneziaWG configuration has no peers")

        val endpoint = endpointRegex.find(canonical)?.groupValues?.get(1)?.trim()
            ?: throw ProxyError.InvalidUrl("AmneziaWG configuration has no Endpoint")
        val (host, port) = parseEndpoint(endpoint)
        val stableId = UUID.nameUUIDFromBytes(
            ("amneziawg\u0000" + canonical).toByteArray(StandardCharsets.UTF_8)
        )
        val derivedName = explicitName?.trim()?.takeIf(String::isNotEmpty)
            ?: nameCommentRegex.find(canonical)?.groupValues?.get(1)?.trim()?.takeIf(String::isNotEmpty)
            ?: host

        return ProxyConfiguration(
            id = stableId,
            name = derivedName,
            serverAddress = host,
            serverPort = port.toUShort(),
            uuid = stableId,
            encryption = "none",
            transport = "udp",
            outboundProtocol = OutboundProtocol.AMNEZIA_WG,
            amneziaWgConfig = canonical,
            muxEnabled = false,
            xudpEnabled = false
        )
    }

    fun toUrl(config: ProxyConfiguration): String {
        val raw = requireNotNull(config.amneziaWgConfig) { "Missing AmneziaWG configuration" }
        val encoded = Base64.getUrlEncoder().withoutPadding()
            .encodeToString(raw.toByteArray(StandardCharsets.UTF_8))
        val name = java.net.URLEncoder.encode(config.name, "UTF-8").replace("+", "%20")
        return "amneziawg://$encoded#$name"
    }

    /**
     * Converts subscription conveniences accepted by INCY into the strict format consumed by
     * the official AmneziaWG Android parser. The original config remains stored in the profile.
     */
    fun normalizeForEngine(raw: String): String {
        var normalized = canonicalize(raw)
            .replace(Regex("(?im)^\\s*\\[device]\\s*$"), "[Interface]")
        normalized = keyLineRegex.replace(normalized) { match ->
            val bytes = match.groupValues[4].chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            match.groupValues[1] + match.groupValues[2] + match.groupValues[3] +
                Base64.getEncoder().encodeToString(bytes) + match.groupValues[5]
        }
        normalized = booleanLineRegex.replace(normalized) { match ->
            val value = when (match.groupValues[4].lowercase()) {
                "on", "yes", "true", "1", "enabled" -> "true"
                "off", "no", "false", "0", "disabled" -> "false"
                else -> match.groupValues[4]
            }
            match.groupValues[1] + match.groupValues[2] + match.groupValues[3] + value + match.groupValues[5]
        }
        return normalized
    }

    fun parseForEngine(raw: String): Config {
        requireSupportedSize(raw)
        val normalized = normalizeForEngine(raw)
        return try {
            Config.parse(ByteArrayInputStream(normalized.toByteArray(StandardCharsets.UTF_8)))
        } catch (error: BadConfigException) {
            val field = error.location.name.takeIf(String::isNotEmpty) ?: error.section.name
            throw ProxyError.InvalidUrl("Invalid AmneziaWG $field: ${error.reason.name.lowercase()}")
        } catch (error: Exception) {
            throw ProxyError.InvalidUrl("Invalid AmneziaWG configuration")
        }
    }

    fun decodeOuterBase64(text: String): String? {
        var compactLength = 0
        var containsWhitespace = false
        for (character in text) {
            if (character.isWhitespace()) {
                containsWhitespace = true
                continue
            }
            if (!character.isBase64Character()) return null
            compactLength++
        }
        if (compactLength == 0) return null

        val compact = if (containsWhitespace) {
            buildString(compactLength) {
                text.forEach { character -> if (!character.isWhitespace()) append(character) }
            }
        } else {
            text
        }
        val missingPadding = (4 - compact.length % 4) % 4
        val padded = if (missingPadding == 0) compact else compact + "=".repeat(missingPadding)
        return runCatching { String(Base64.getDecoder().decode(padded), StandardCharsets.UTF_8) }
            .recoverCatching { String(Base64.getUrlDecoder().decode(padded), StandardCharsets.UTF_8) }
            .getOrNull()
    }

    private fun Char.isBase64Character(): Boolean =
        this in 'A'..'Z' || this in 'a'..'z' || this in '0'..'9' ||
            this == '+' || this == '/' || this == '-' || this == '_' || this == '='

    private fun decodeBase64Url(value: String): String? {
        val padded = value.trim() + "=".repeat((4 - value.trim().length % 4) % 4)
        return runCatching { String(Base64.getUrlDecoder().decode(padded), StandardCharsets.UTF_8) }
            .recoverCatching { String(Base64.getDecoder().decode(padded), StandardCharsets.UTF_8) }
            .getOrNull()
    }

    private fun canonicalize(raw: String): String = raw
        .removePrefix("\uFEFF")
        .replace("\r\n", "\n")
        .replace('\r', '\n')
        .trim()

    private fun requireSupportedSize(raw: String) {
        if (raw.length > MAX_RAW_CONFIG_CHARS) {
            throw ProxyError.InvalidUrl("AmneziaWG configuration exceeds the size limit")
        }
    }

    private fun requirePrivateKeyInInterface(raw: String) {
        var section: String? = null
        var valid = false
        raw.lineSequence().forEach { line ->
            sectionRegex.matchEntire(line.trim())?.let {
                section = it.groupValues[1].lowercase()
                return@forEach
            }
            if (section == "interface" && privateKeyRegex.containsMatchIn(line)) valid = true
        }
        if (!valid) throw ProxyError.InvalidUrl("PrivateKey must be inside [Interface]")
    }

    private fun parseEndpoint(raw: String): Pair<String, Int> {
        val value = raw.trim()
        val host: String
        val portText: String
        if (value.startsWith("[")) {
            val close = value.indexOf(']')
            if (close <= 1 || close + 2 > value.length || value[close + 1] != ':') {
                throw ProxyError.InvalidUrl("Invalid AmneziaWG Endpoint")
            }
            host = value.substring(1, close)
            portText = value.substring(close + 2)
        } else {
            val separator = value.lastIndexOf(':')
            if (separator <= 0) throw ProxyError.InvalidUrl("Invalid AmneziaWG Endpoint")
            host = value.substring(0, separator)
            portText = value.substring(separator + 1)
        }
        val port = portText.toIntOrNull()?.takeIf { it in 1..65535 }
            ?: throw ProxyError.InvalidUrl("Invalid AmneziaWG Endpoint port")
        return host to port
    }
}
