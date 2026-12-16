package pw.idrug.connections.connection

internal object SubscriptionRefreshPolicy {
    const val INTERVAL_KEY = "subscriptionRefreshHours"
    const val LOW_BATTERY_KEY = "deferSubscriptionsOnLowBattery"
    const val DEFAULT_INTERVAL_HOURS = 6
    val intervals = listOf(1, 6, 12, 24)

    fun interval(value: Int): Int = value.takeIf { it in intervals } ?: 1

    fun isDue(now: Long, updatedAt: Long, providerHours: Long?, userHours: Int): Boolean {
        val hours = maxOf((providerHours ?: 1L).coerceIn(1L, 720L), interval(userHours).toLong())
        // A wall-clock rollback must not suppress updates indefinitely.
        return now < updatedAt || now - updatedAt >= hours * 3_600_000L
    }
}
