package pw.idrug.connections.engine.util

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/** Queries outlive individual callers, but never outlive their physical network. */
internal class DnsQueryGeneration {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    fun launch(onComplete: () -> Unit, query: suspend () -> Unit): Job =
        scope.launch { query() }.also { job ->
            // A cancelled-before-dispatch coroutine never enters a try/finally
            // in its body. Release permits and single-flight entries here.
            job.invokeOnCompletion { onComplete() }
        }

    fun retire() = scope.cancel()
}
