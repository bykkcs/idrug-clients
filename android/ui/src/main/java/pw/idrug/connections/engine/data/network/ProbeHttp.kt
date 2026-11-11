package pw.idrug.connections.engine.data.network

import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.*

/** No redirects, caches, retries, insecure TLS or fallback to a direct socket. */
internal suspend fun probeHttp(client: OkHttpClient, url: String = "https://www.gstatic.com/generate_204"): Int {
    val call = client.newCall(Request.Builder()
        .url(url)
        .header("Cache-Control", "no-cache, no-store").build())
    val startedAt = System.nanoTime()
    return suspendCancellableCoroutine { continuation ->
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: java.io.IOException) {
                continuation.resumeWith(Result.success(-1))
            }
            override fun onResponse(call: Call, response: Response) {
                val delay = runCatching {
                    response.use {
                        if (!ProbeResponsePolicy.accepted(it.code, it.peekBody(1024).string())) -1
                        else ((System.nanoTime() - startedAt) / 1_000_000).coerceAtLeast(1).toInt()
                    }
                }.getOrDefault(-1)
                continuation.resumeWith(Result.success(delay))
            }
        })
    }
}
