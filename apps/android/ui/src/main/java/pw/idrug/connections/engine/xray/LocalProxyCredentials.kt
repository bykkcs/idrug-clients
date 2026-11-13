package pw.idrug.connections.engine.xray

import java.security.SecureRandom

/** Per-core capability, never persisted in profiles or included in diagnostics. */
internal class LocalProxyCredentials private constructor(val username: String, val password: String) {
    override fun toString(): String = "LocalProxyCredentials([redacted])"

    companion object {
        fun create(): LocalProxyCredentials {
            val random = SecureRandom()
            fun secret(): String = ByteArray(24).also(random::nextBytes)
                .joinToString("") { "%02x".format(it.toInt() and 0xff) }
            return LocalProxyCredentials(secret(), secret())
        }
    }
}
