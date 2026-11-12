package pw.idrug.connections.engine.xray

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class XrayRuntimeTransitionTest {
    /** Only the packet ownership seam is faked here; pinned-core integration
     * tests separately exercise real FakeDNS lookup and cached-IP connections. */
    private class PacketOwner(val transition: XrayRuntimeTransition) {
        val mappings = mutableMapOf("198.18.0.1" to "cached.example")
        val events = mutableListOf<String>()
        var attachedMappings: MutableMap<String, String>? = mappings
        var consumerGeneration: Long? = 0
        var coreReady = true

        fun quiesce() {
            events += "quiesce"
            consumerGeneration = null
            coreReady = false
        }

        fun activate() {
            events += "activate"
            assertNull(consumerGeneration)
            assertEquals(XrayRuntimeTransition.Phase.STARTING, transition.phase)
            attachedMappings = mappings
            coreReady = true
        }

        fun restore() {
            events += "restore"
            assertNull(consumerGeneration)
            attachedMappings = mappings
            coreReady = true
        }

        fun resume() {
            events += "resume"
            assertTrue(coreReady)
            assertSame(mappings, attachedMappings)
            assertEquals("cached.example", attachedMappings?.get("198.18.0.1"))
            consumerGeneration = transition.generation
        }

        fun accepts(generation: Long) = consumerGeneration == generation && coreReady
    }

    @Test
    fun `packet ownership turns over only after replacement is ready`() {
        val transition = XrayRuntimeTransition()
        val packets = PacketOwner(transition)
        repeat(3) {
            val previousGeneration = transition.generation
            transition.replace(
                quiesce = {
                    assertEquals(XrayRuntimeTransition.Phase.QUIESCING, transition.phase)
                    packets.quiesce()
                    assertFalse(packets.accepts(previousGeneration))
                },
                activate = {
                    assertFalse(packets.accepts(transition.generation))
                    packets.activate()
                },
                restore = { throw AssertionError("Successful activation must not roll back") },
                resume = packets::resume
            )
            assertEquals(previousGeneration + 1, transition.generation)
            assertEquals(XrayRuntimeTransition.Phase.READY, transition.phase)
            assertFalse(packets.accepts(previousGeneration))
            assertTrue(packets.accepts(transition.generation))
        }
        assertEquals(List(3) { listOf("quiesce", "activate", "resume") }.flatten(), packets.events)
    }

    @Test
    fun `failed activation rolls back with mappings intact before resuming packets`() {
        val transition = XrayRuntimeTransition()
        val packets = PacketOwner(transition)
        val failure = IllegalStateException("Replacement failed")
        assertSame(failure, assertThrows(IllegalStateException::class.java) {
            transition.replace(
                quiesce = packets::quiesce,
                activate = {
                    packets.events += "activate-failed"
                    assertNull(packets.consumerGeneration)
                    throw failure
                },
                restore = packets::restore,
                resume = packets::resume
            )
        })
        assertEquals(listOf("quiesce", "activate-failed", "quiesce", "restore", "resume"), packets.events)
        assertEquals(2L, transition.generation)
        assertEquals(XrayRuntimeTransition.Phase.READY, transition.phase)
        assertSame(packets.mappings, packets.attachedMappings)
        assertFalse(packets.accepts(0))
        assertFalse(packets.accepts(1))
        assertTrue(packets.accepts(2))
    }

    @Test
    fun `partially resumed consumer is quiesced before rollback`() {
        val transition = XrayRuntimeTransition()
        val packets = PacketOwner(transition)
        var resumeAttempts = 0
        assertThrows(IllegalStateException::class.java) {
            transition.replace(
                quiesce = packets::quiesce,
                activate = packets::activate,
                restore = packets::restore,
                resume = {
                    packets.resume()
                    if (++resumeAttempts == 1) throw IllegalStateException("Consumer start failed")
                }
            )
        }
        assertEquals(listOf("quiesce", "activate", "resume", "quiesce", "restore", "resume"), packets.events)
        assertEquals(XrayRuntimeTransition.Phase.READY, transition.phase)
        assertFalse(packets.accepts(1))
        assertTrue(packets.accepts(2))
    }

    @Test
    fun `activation and rollback failure preserve both errors and leave packets stopped`() {
        val transition = XrayRuntimeTransition()
        val packets = PacketOwner(transition)
        val activationFailure = IllegalStateException("Activation failed")
        val rollbackFailure = IllegalArgumentException("Rollback failed")
        assertSame(activationFailure, assertThrows(IllegalStateException::class.java) {
            transition.replace(
                quiesce = packets::quiesce,
                activate = { throw activationFailure },
                restore = { throw rollbackFailure },
                resume = { throw AssertionError("Must never resume after failed restoration") }
            )
        })
        assertEquals(XrayRuntimeTransition.Phase.FAILED, transition.phase)
        assertEquals(listOf(rollbackFailure), activationFailure.suppressed.toList())
        assertNull(packets.consumerGeneration)
        assertSame(packets.mappings, packets.attachedMappings)
    }

    @Test
    fun `failed initial quiesce never starts a replacement generation`() {
        val transition = XrayRuntimeTransition()
        val failure = IllegalStateException("Quiesce failed")
        assertSame(failure, assertThrows(IllegalStateException::class.java) {
            transition.replace(
                quiesce = { throw failure },
                activate = { throw AssertionError("Unsafe activation") },
                restore = { throw AssertionError("Unsafe restoration") },
                resume = { throw AssertionError("Unsafe resume") }
            )
        })
        assertEquals(XrayRuntimeTransition.Phase.FAILED, transition.phase)
        assertEquals(0L, transition.generation)
    }

    @Test
    fun `failed rollback resume also removes its partially started consumer`() {
        val transition = XrayRuntimeTransition()
        val packets = PacketOwner(transition)
        val activationFailure = IllegalStateException("Activation failed")
        val resumeFailure = IllegalArgumentException("Rollback consumer failed")
        assertSame(activationFailure, assertThrows(IllegalStateException::class.java) {
            transition.replace(
                quiesce = packets::quiesce,
                activate = { throw activationFailure },
                restore = packets::restore,
                resume = {
                    packets.resume()
                    throw resumeFailure
                }
            )
        })
        assertEquals(XrayRuntimeTransition.Phase.FAILED, transition.phase)
        assertNull(packets.consumerGeneration)
        assertFalse(packets.accepts(transition.generation))
        assertTrue(activationFailure.suppressed.contains(resumeFailure))
    }

    @Test
    fun `concurrent updates cannot interleave packet and core generations`() {
        val transition = XrayRuntimeTransition()
        val activationEntered = CountDownLatch(1)
        val finishActivation = CountDownLatch(1)
        val secondStarted = CountDownLatch(1)
        val secondQuiesced = CountDownLatch(1)
        val events = mutableListOf<String>()
        val workers = Executors.newFixedThreadPool(2)
        try {
            val first = workers.submit {
                transition.replace(
                    quiesce = { events += "quiesce-1" },
                    activate = {
                        events += "activate-1"
                        activationEntered.countDown()
                        assertTrue(finishActivation.await(5, TimeUnit.SECONDS))
                    },
                    restore = { throw AssertionError("Unexpected restore") },
                    resume = { events += "resume-1" }
                )
            }
            assertTrue(activationEntered.await(5, TimeUnit.SECONDS))
            val second = workers.submit {
                secondStarted.countDown()
                transition.replace(
                    quiesce = { events += "quiesce-2"; secondQuiesced.countDown() },
                    activate = { events += "activate-2" },
                    restore = { throw AssertionError("Unexpected restore") },
                    resume = { events += "resume-2" }
                )
            }
            assertTrue(secondStarted.await(5, TimeUnit.SECONDS))
            assertFalse(secondQuiesced.await(100, TimeUnit.MILLISECONDS))
            finishActivation.countDown()
            first.get(5, TimeUnit.SECONDS)
            second.get(5, TimeUnit.SECONDS)
            assertEquals(listOf("quiesce-1", "activate-1", "resume-1", "quiesce-2", "activate-2", "resume-2"), events)
            assertEquals(2L, transition.generation)
            assertEquals(XrayRuntimeTransition.Phase.READY, transition.phase)
        } finally {
            finishActivation.countDown()
            workers.shutdownNow()
            assertTrue(workers.awaitTermination(5, TimeUnit.SECONDS))
        }
    }
}
