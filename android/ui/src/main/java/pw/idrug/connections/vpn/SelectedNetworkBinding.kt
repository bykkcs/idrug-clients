package pw.idrug.connections.vpn

/** Use the same rank at cold start and callback refresh; keep equal-rank paths stable. */
internal fun <N : Any> selectRankedNetwork(
    candidates: List<Pair<N, Int>>,
    selected: N?,
    default: N?
): N? = candidates.maxWithOrNull(
    compareBy<Pair<N, Int>> { it.second }
        .thenBy { it.first == selected }
        .thenBy { it.first == default }
)?.first

/** One lock owns selection, advertisement and pre-connect socket setup. */
internal class SelectedNetworkBinding<N : Any>(
    private val protect: (Int) -> Boolean,
    private val bind: (N, Int) -> Boolean,
    private val advertise: (N?) -> Boolean
) {
    data class Selection<N>(val network: N?, val generation: Long)

    private val lock = Any()
    private var selected = Selection<N>(null, 0)

    fun snapshot(): Selection<N> = synchronized(lock) { selected }

    fun select(network: N?): Boolean = synchronized(lock) {
        val next = Selection(network, selected.generation + 1)
        // A rejected advertisement must never leave a new route enabled.
        selected = Selection(null, next.generation)
        if (!advertise(network)) return@synchronized false
        if (selected.generation != next.generation) return@synchronized false
        selected = next
        true
    }

    fun lost(network: N): Boolean = synchronized(lock) {
        if (selected.network != network) return@synchronized false
        selected = Selection(null, selected.generation + 1)
        advertise(null)
        true
    }

    fun protectAndBind(
        fd: Int,
        expected: Selection<N> = snapshot(),
        allowBindFailure: Boolean = false
    ): Boolean = synchronized(lock) {
        val network = expected.network ?: return@synchronized false
        if (fd < 0 || selected != expected) return@synchronized false
        if (!protect(fd) || selected != expected) return@synchronized false
        val bound = runCatching { bind(network, fd) }.getOrDefault(false)
        if (!bound && !allowBindFailure) return@synchronized false
        // Also reject a reentrant invalidation from a platform/test callback.
        selected == expected
    }

    /** Initial Builder advertisement and establishment use the same selection. */
    fun <T> withSelection(block: (Selection<N>) -> T): T = synchronized(lock) { block(selected) }
}
