package pw.idrug.connections.play

import okio.ByteString.Companion.encodeUtf8

/** Byte-for-byte contract with backend play_payment.request_hash. No raw token to Google. */
object PlayPaymentProof {
    fun requestHash(token: String, requestId: String, country: String, version: Int): String =
        listOf(
            "idrug-play-policy-v1", "pw.idrug.connections", version.toString(),
            "googleplay", requestId, country, token.encodeUtf8().sha256().hex()
        ).joinToString("\n").encodeUtf8().sha256().base64Url().trimEnd('=')
}
