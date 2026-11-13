package pw.idrug.connections.connection

/** Reference repair never expands a user's reserve choice when old IDs were ambiguous. */
internal object ProfileIdentityReferences {
    const val LATENCY_PREFERENCES = "idrug_ui"
    const val LATENCY_RESULTS = "latency_results_http_estimate_v3"

    fun reserves(ids: List<String>, replacements: Map<String, List<String>>): List<String> =
        ids.map { replacements[it]?.firstOrNull() ?: it }.distinct()

    fun latency(values: Set<String>, replacements: Map<String, List<String>>): Set<String> {
        val result = linkedMapOf<String, String>()
        // A result already attached to a current ID wins over an older migrated observation.
        values.sorted().filter { it.substringBefore('|') !in replacements }.forEach {
            result[it.substringBefore('|')] = it
        }
        values.sorted().forEach { value ->
            val old = value.substringBefore('|')
            val next = replacements[old]?.firstOrNull() ?: old
            result.putIfAbsent(next, next + value.removePrefix(old))
        }
        return result.values.toSet()
    }
}
