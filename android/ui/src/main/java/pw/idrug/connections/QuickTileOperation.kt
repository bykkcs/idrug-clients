package pw.idrug.connections

import kotlinx.coroutines.*
import pw.idrug.connections.connection.ConnectionState

/** Process-owned operation survives TileService rebinding; only the latest tap publishes state. */
internal object QuickTileOperation {
    @Volatile var pending: ConnectionState? = null
        private set
    @Volatile var failed: Boolean = false
        private set
    private var revision = 0L
    private var job: Job? = null

    // Entry points are called on the main thread, including completion publication.
    fun launch(state: ConnectionState, refresh: () -> Unit, work: suspend () -> Unit) {
        val ticket = ++revision
        job?.cancel()
        pending = state
        failed = false
        refresh()
        job = Application.getCoroutineScope().launch(Dispatchers.IO) {
            var failure = false
            try { work() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { failure = true }
            finally {
                withContext(NonCancellable + Dispatchers.Main.immediate) {
                    if (ticket == revision) {
                        pending = null
                        failed = failure
                        job = null
                        refresh()
                    }
                }
            }
        }
    }

    fun cancel() { ++revision; job?.cancel(); job = null; pending = null; failed = false }
    fun clearFailure() { failed = false }
}
