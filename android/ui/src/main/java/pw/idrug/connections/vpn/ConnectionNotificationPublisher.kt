package pw.idrug.connections.vpn

/** Everything that can change the rendered connection notification. */
internal data class ConnectionNotificationContent(
    val title: String,
    val detail: String?,
    val promoted: Boolean,
    val shortText: String?
)

/** Main-thread owned. Foreground promotion must never be skipped. */
internal class ConnectionNotificationPublisher {
    private var lastPublished: ConnectionNotificationContent? = null

    fun publish(
        content: ConnectionNotificationContent,
        force: Boolean = false,
        action: () -> Unit
    ) {
        if (!force && content == lastPublished) return
        action()
        // Do not suppress a retry if notification construction/publication failed.
        lastPublished = content
    }
}
