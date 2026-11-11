package pw.idrug.connections.vpn

import java.io.File

/** Preserve String identity for the parser cache, but never trust file metadata. */
internal class RoutingDescriptorReader {
    private var cached: String? = null

    @Synchronized
    fun read(file: File): String? {
        // Runs only when applying a core generation, on the lifecycle worker.
        // Atomic rename makes an opened file a complete old or new descriptor.
        val current = runCatching { file.readText() }.getOrNull()
        if (current != cached) cached = current
        return cached
    }
}
