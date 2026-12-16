package pw.idrug.connections.engine.data.network

import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.selects.select

/** One request on a fast healthy path; hedge a slow/dead endpoint without serial timeouts. */
internal suspend fun trafficHealthProbe(
    hedgeDelayMillis: Long = 1_500,
    request: suspend (String) -> Boolean
): Boolean = coroutineScope {
    val first = async { request("https://www.gstatic.com/generate_204") }
    val second = async {
        delay(hedgeDelayMillis)
        request("https://cp.cloudflare.com/generate_204")
    }
    try {
        select {
            first.onAwait { healthy -> if (healthy) true else second.await() }
            second.onAwait { healthy -> if (healthy) true else first.await() }
        }
    } finally {
        first.cancel()
        second.cancel()
    }
}
