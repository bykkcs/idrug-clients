package pw.idrug.connections.account

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

/** Bounded, foreground-only reconciliation after an explicit device removal. */
internal suspend fun recoverSubscriptionAfterRemoval(
    stillActive: () -> Boolean,
    slotReleased: suspend () -> Boolean,
    refreshSubscription: suspend () -> Unit,
    pause: suspend (Long) -> Unit = { delay(it) },
    retryRefreshOn: (Throwable) -> Boolean = { false }
): Boolean {
    for (attempt in 0..5) {
        if (!stillActive()) return false
        if (attempt > 0) pause(2_000L)
        if (!stillActive()) return false
        if (slotReleased()) {
            // The local slot can disappear before remote panels finish deleting the device.
            // During that window re-admission of the same HWID returns device_revoked.
            for (refreshAttempt in 0..11) {
                if (!stillActive()) return false
                if (refreshAttempt > 0) pause(5_000L)
                if (!stillActive()) return false
                try {
                    refreshSubscription()
                    return true
                } catch (failure: CancellationException) {
                    throw failure
                } catch (failure: Exception) {
                    if (!retryRefreshOn(failure)) throw failure
                }
            }
            return false
        }
    }
    // Keep the pending intent in the ViewModel; reconcile on the next foreground entry.
    return false
}
