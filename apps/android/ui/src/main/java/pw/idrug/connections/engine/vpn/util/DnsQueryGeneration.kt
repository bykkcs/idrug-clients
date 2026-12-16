package pw.idrug.connections.engine.util

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/** Queries outlive individual callers, but never outlive their physical network. */
internal class DnsQueryGeneration {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @OptIn(ExperimentalCoroutinesApi::class, DelicateCoroutinesApi::class)
    fun launch(onComplete: () -> Unit, query: suspend () -> Unit): Job =
        // Enter the cleanup boundary even when retirement wins before dispatch.
        // ensureActive prevents the retired generation from executing the query.
        scope.launch(start = CoroutineStart.ATOMIC) {
            try {
                ensureActive()
                query()
            } finally {
                // Cleanup belongs to the body, before Job completion. A joined
                // query therefore cannot still own a permit/single-flight entry.
                onComplete()
            }
        }

    fun retire() = scope.cancel()
}
