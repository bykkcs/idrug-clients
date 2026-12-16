package pw.idrug.connections.engine.data.network

import android.os.ParcelFileDescriptor
import java.io.File
import java.io.IOException

internal class ProbeNetworkUnavailable : IOException()

/** Binder transports only the read-only descriptor. The private file has no directory entry while in use. */
internal fun openProbeBatch(directory: File, json: String): ParcelFileDescriptor {
    val file = File.createTempFile("probe-", ".tmp", directory)
    try {
        file.outputStream().use { writer ->
            val reader = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            try {
                if (!file.delete()) throw IOException("Could not unlink the probe batch")
                writer.write(json.toByteArray(Charsets.UTF_8))
                return reader
            } catch (error: Throwable) {
                reader.close()
                throw error
            }
        }
    } finally {
        file.delete()
    }
}
