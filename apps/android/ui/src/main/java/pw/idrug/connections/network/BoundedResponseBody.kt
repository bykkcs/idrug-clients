package pw.idrug.connections.network

import java.io.ByteArrayOutputStream
import okhttp3.ResponseBody

/** Reads a response without allowing a server to exhaust the app heap. */
fun ResponseBody.readBytesLimited(maxBytes: Int): ByteArray {
    require(maxBytes > 0)
    val declared = contentLength()
    require(declared < 0 || declared <= maxBytes) { "Ответ сервера слишком большой" }
    val initialCapacity = if (declared in 1..maxBytes.toLong()) declared.toInt() else 8_192
    val output = ByteArrayOutputStream(initialCapacity)
    val buffer = ByteArray(8_192)
    byteStream().use { input ->
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            require(output.size() <= maxBytes - count) { "Ответ сервера слишком большой" }
            output.write(buffer, 0, count)
        }
    }
    return output.toByteArray()
}

fun ResponseBody.readUtf8Limited(maxBytes: Int): String =
    String(readBytesLimited(maxBytes), Charsets.UTF_8)
