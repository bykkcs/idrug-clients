package pw.idrug.connections.engine.xray

/** The packet owner is stopped before either a replacement or rollback starts. */
internal class XrayRuntimeTransition {
    enum class Phase { IDLE, QUIESCING, STARTING, READY, FAILED }
    @Volatile var phase = Phase.IDLE
        private set
    @Volatile var generation = 0L
        private set

    @Synchronized
    fun replace(
        quiesce: () -> Unit,
        activate: () -> Unit,
        restore: () -> Unit,
        resume: () -> Unit
    ) {
        phase = Phase.QUIESCING
        try {
            quiesce()
        } catch (failure: Throwable) {
            phase = Phase.FAILED
            throw failure
        }
        phase = Phase.STARTING
        generation++
        try {
            activate()
            resume()
            phase = Phase.READY
        } catch (failure: Throwable) {
            try {
                // A failed resume might have partially created a consumer.
                quiesce()
                generation++
                restore()
                resume()
                phase = Phase.READY
            } catch (rollbackFailure: Throwable) {
                try {
                    quiesce()
                } catch (cleanupFailure: Throwable) {
                    rollbackFailure.addSuppressed(cleanupFailure)
                }
                phase = Phase.FAILED
                failure.addSuppressed(rollbackFailure)
            }
            throw failure
        }
    }
}
