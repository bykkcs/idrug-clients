package pw.idrug.connections.util

import kotlinx.coroutines.CancellationException

/**
 * Result wrapper for coroutine code.
 *
 * Kotlin's regular runCatching also captures [CancellationException], which can keep work and
 * state updates alive after their coroutine was cancelled. Cancellation must always propagate.
 */
inline fun <T> runCatchingPreservingCancellation(block: () -> T): Result<T> =
    try {
        Result.success(block())
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (failure: Throwable) {
        Result.failure(failure)
    }

/** Rethrows structured-concurrency cancellation before generic retry/fallback handling. */
fun Throwable.rethrowIfCancellation() {
    if (this is CancellationException) throw this
}
