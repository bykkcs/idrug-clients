package pw.idrug.connections.vpn

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** A deadline abandons publication, never transfers the native resources. */
internal class NativeTransitionCompletion(private val onFinished: (NativeTransitionCompletion) -> Unit) {
    private val done = CountDownLatch(1)
    private val completed = AtomicBoolean(false)
    @Volatile var abandoned = false
        private set
    @Volatile var failure: Throwable? = null
        private set

    fun finish(error: Throwable? = null) {
        if (!completed.compareAndSet(false, true)) return
        failure = error
        done.countDown()
        onFinished(this)
    }

    fun await(timeout: Long, unit: TimeUnit): Boolean {
        val finished = try {
            done.await(timeout, unit)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        if (!finished) abandoned = true
        return finished
    }

    fun requireCurrent(isCurrent: Boolean) {
        check(!abandoned && isCurrent) { "Native transition was superseded or timed out" }
    }
}
