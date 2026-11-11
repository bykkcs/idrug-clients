package pw.idrug.connections.engine.protocol.shadowsocks

/** Supported Shadowsocks method names used by subscription validation. */
enum class ShadowsocksCipher(
    val keySize: Int,
    val isSS2022: Boolean = false
) {
    AES_128_GCM(16),
    AES_256_GCM(32),
    CHACHA20_POLY1305(32),
    NONE(0),
    BLAKE3_AES_128_GCM(16, true),
    BLAKE3_AES_256_GCM(32, true),
    BLAKE3_CHACHA20_POLY1305(32, true);

    companion object {
        fun fromMethod(method: String): ShadowsocksCipher? = when (method.lowercase()) {
            "aes-128-gcm" -> AES_128_GCM
            "aes-256-gcm" -> AES_256_GCM
            "chacha20-ietf-poly1305", "chacha20-poly1305" -> CHACHA20_POLY1305
            "none", "plain" -> NONE
            "2022-blake3-aes-128-gcm" -> BLAKE3_AES_128_GCM
            "2022-blake3-aes-256-gcm" -> BLAKE3_AES_256_GCM
            "2022-blake3-chacha20-poly1305" -> BLAKE3_CHACHA20_POLY1305
            else -> null
        }
    }
}
