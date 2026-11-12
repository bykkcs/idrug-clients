package pw.idrug.connections.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import pw.idrug.connections.connection.nextRoutingRevision

class RoutingDescriptorReaderTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test
    fun `same length and timestamp replacement invalidates descriptor`() {
        val file = temporary.newFile("routing.json")
        val reader = RoutingDescriptorReader()
        file.writeText("{\"route\":\"one\"}")
        val first = reader.read(file)
        assertSame(first, reader.read(file))
        val timestamp = file.lastModified()
        file.writeText("{\"route\":\"two\"}")
        assertTrue(file.setLastModified(timestamp))
        assertEquals("{\"route\":\"two\"}", reader.read(file))
        assertTrue(file.delete())
        assertNull(reader.read(file))
        file.writeText("{\"route\":\"one\"}")
        assertEquals(first, reader.read(file))
    }

    @Test
    fun `rapid updates clock rollback and overflow still notify preferences`() {
        assertEquals(101L, nextRoutingRevision(100L, 100L))
        assertEquals(101L, nextRoutingRevision(100L, 90L))
        assertEquals(200L, nextRoutingRevision(100L, 200L))
        assertEquals(Long.MIN_VALUE, nextRoutingRevision(Long.MAX_VALUE, 100L))
    }
}
