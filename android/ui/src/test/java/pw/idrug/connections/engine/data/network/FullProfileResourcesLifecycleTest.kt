package pw.idrug.connections.engine.data.network

import java.io.File
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class FullProfileResourcesLifecycleTest {
    private fun resource(number: Int) = buildJsonObject {
        putJsonObject("domain") { put("rules", JsonArray(listOf(JsonPrimitive("domain:site$number.example")))) }
        putJsonObject("ip") { }
    }

    @Test fun collectionKeepsStoredAndActiveRevisionsUntilLastOwnerCloses() {
        val directory = java.nio.file.Files.createTempDirectory("full-resource-lifecycle").toFile()
        try {
            val store = FullProfileResources(directory)
            val stored = store.put(resource(1))
            val active = store.put(resource(2))
            val obsolete = store.put(resource(3))
            val first = store.pin(active)
            val second = FullProfileResources(directory).pin(active)
            val later = System.currentTimeMillis() + 2 * 60 * 60 * 1000L
            assertEquals(1, store.collect(setOf(stored), later))
            assertFalse(File(directory, obsolete).exists())
            assertEquals(resource(2), store.read(active))
            first.close(); first.close()
            assertEquals(0, store.collect(setOf(stored), later))
            second.close()
            assertEquals(1, store.collect(setOf(stored), later))
            assertEquals(resource(1), store.read(stored))
        } finally { directory.deleteRecursively() }
    }

    @Test fun pendingImportsHaveGraceButUnreferencedHistoryIsBounded() {
        val directory = java.nio.file.Files.createTempDirectory("full-resource-bounds").toFile()
        try {
            val store = FullProfileResources(directory)
            val ids = (0..15).map { store.put(resource(it)) }
            store.collect(emptySet())
            assertEquals(8, directory.listFiles()!!.size)
            assertTrue(ids.any { File(directory, it).isFile })
            store.collect(emptySet(), System.currentTimeMillis() + 2 * 60 * 60 * 1000L)
            assertEquals(0, directory.listFiles()!!.size)
        } finally { directory.deleteRecursively() }
    }
}
