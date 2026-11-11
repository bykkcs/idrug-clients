package pw.idrug.connections.engine.data.repository

import android.util.AtomicFile
import java.util.concurrent.Executors
import java.io.File

/** Restore AtomicFile's backup before parsing a previously interrupted write. */
internal fun File.readTextAtomic(): String =
    AtomicFile(this).openRead().bufferedReader(Charsets.UTF_8).use { it.readText() }

internal fun File.hasAtomicSnapshot(): Boolean =
    exists() || File(path + ".bak").exists()

/**
 * Writes [text] to [this] atomically: writes to a sibling `.tmp` file then
 * commits it through Android's [AtomicFile], so a crash or kill mid-write
 * leaves either the previous file or the new one — never a half-written
 * file that the next launch can't decode.
 *
 * The framework keeps and restores a backup if a write cannot be completed.
 */
internal fun File.writeTextAtomic(text: String) {
    val atomicFile = AtomicFile(this)
    val output = atomicFile.startWrite()
    try {
        output.write(text.toByteArray(Charsets.UTF_8))
        atomicFile.finishWrite(output)
    } catch (error: Throwable) {
        atomicFile.failWrite(output)
        throw error
    }
}

/**
 * FIFO writer: AtomicFile does not serialize concurrent writers. Publish
 * snapshots without blocking callers, preserving submission order on disk.
 */
internal val repositoryWriter = Executors.newSingleThreadExecutor { task ->
    Thread(task, "idrug-repository-writer").apply { isDaemon = true }
}

/** Schedules an async write. Errors are swallowed and printed; the in-memory state is the source of truth. */
internal fun File.writeTextAsync(text: String, onError: ((Throwable) -> Unit)? = null) {
    repositoryWriter.execute {
        try {
            writeTextAtomic(text)
        } catch (e: Throwable) {
            onError?.invoke(e) ?: println("Atomic write failed for ${this@writeTextAsync.name}: $e")
        }
    }
}
