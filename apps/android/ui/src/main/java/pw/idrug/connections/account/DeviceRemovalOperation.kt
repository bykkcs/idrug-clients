package pw.idrug.connections.account

import pw.idrug.connections.util.runCatchingPreservingCancellation

/** Mutations may have reached the server before cancellation; completion always releases the UI lease. */
internal suspend fun executeDeviceRemoval(
    remove: suspend () -> AccountDeviceRemoval,
    onRemoved: (AccountDeviceRemoval) -> Unit,
    onFailure: (Throwable) -> Unit,
    onFinished: () -> Unit,
) {
    try {
        runCatchingPreservingCancellation { remove() }.onSuccess(onRemoved).onFailure(onFailure)
    } finally {
        onFinished()
    }
}
