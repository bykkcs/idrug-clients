package pw.idrug.connections.network

import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Response

/** Cancellation covers headers AND body consumption; never returns an unowned response. */
internal suspend fun <T> Call.withCancellableResponse(block: suspend (Response) -> T): T =
    withContext(Dispatchers.IO) {
        coroutineScope {
            val call = this@withCancellableResponse
            // This child suspends immediately and does no blocking work. Unconfined
            // lets cancellation close the socket even while the IO thread is reading.
            val cancelOnExit = launch(Dispatchers.Unconfined, start = CoroutineStart.UNDISPATCHED) {
                try { awaitCancellation() } finally { call.cancel() }
            }
            try {
                ensureActive()
                call.execute().use { response ->
                    ensureActive()
                    block(response).also { ensureActive() }
                }
            } catch (failure: Exception) {
                // Socket.close on cancellation throws IOException. Preserve the
                // coroutine cancellation instead of reporting a network failure.
                ensureActive()
                throw failure
            } finally {
                cancelOnExit.cancel()
            }
        }
    }
