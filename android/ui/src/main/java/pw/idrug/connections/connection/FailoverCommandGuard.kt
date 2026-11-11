package pw.idrug.connections.connection

/** Gate for every post-await action: STOP/new config/settings always supersede a probe. */
internal object FailoverCommandGuard {
    fun accepts(
        enabled: Boolean, sameService: Boolean,
        expectedController: Long, controller: Long,
        expectedPreferences: Long, preferences: Long,
        expectedRequest: Long, request: Long?
    ): Boolean = enabled && sameService && expectedController == controller &&
        expectedPreferences == preferences && expectedRequest == request
}
