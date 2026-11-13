package pw.idrug.connections.vpn

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SelectedNetworkBindingTest {
    @Test fun `optional bind failure preserves protection but never stale selection`() {
        val f = Fixture()
        f.binding.select("wifi")
        val selected = f.binding.snapshot()
        f.bindResult = false
        assertTrue(f.binding.protectAndBind(17, selected, allowBindFailure = true))
        f.binding.lost("wifi")
        assertFalse(f.binding.protectAndBind(18, selected, allowBindFailure = true))
        assertFalse(f.binding.protectAndBind(19, allowBindFailure = true))
    }

    @Test fun `optional bind cannot accept invalidation during platform call`() {
        val f = Fixture()
        f.binding.select("wifi")
        f.duringBind = { f.binding.lost("wifi") }
        f.bindResult = false
        assertFalse(f.binding.protectAndBind(17, allowBindFailure = true))
    }
    @Test
    fun `cold and warm selection both rank above a lower scored Android default`() {
        val candidates = listOf("cellular" to 40, "wifi" to 80)
        assertEquals("wifi", selectRankedNetwork(candidates, selected = null, default = "cellular"))
        assertEquals("wifi", selectRankedNetwork(candidates, selected = "wifi", default = "cellular"))
        assertEquals("wifi", selectRankedNetwork(candidates, selected = "cellular", default = "cellular"))
    }

    @Test
    fun `equal ranks retain selected network regardless of candidate order`() {
        val candidates = listOf("wifi" to 80, "ethernet" to 80, "cellular" to 40)
        for (ordered in listOf(candidates, candidates.reversed())) {
            assertEquals("wifi", selectRankedNetwork(ordered, selected = "wifi", default = "ethernet"))
            assertEquals("ethernet", selectRankedNetwork(ordered, selected = null, default = "ethernet"))
        }
    }

    @Test
    fun `lost ranked network is replaced by highest remaining candidate`() {
        val remaining = listOf("cellular" to 40, "ethernet" to 70)
        assertEquals("ethernet", selectRankedNetwork(remaining, selected = "wifi", default = "cellular"))
    }

    @Test
    fun `no ranked candidates returns null even with stale selected and default networks`() {
        assertNull(selectRankedNetwork(emptyList(), selected = "wifi", default = "cellular"))
    }

    private class Fixture {
        val calls = mutableListOf<String>()
        var advertised: String? = null
        var protectResult = true
        var bindResult = true
        var publishResult = true
        var duringProtect: (() -> Unit)? = null
        var duringBind: (() -> Unit)? = null
        val binding = SelectedNetworkBinding<String>(
            protect = { fd ->
                calls += "protect:$fd"
                duringProtect?.invoke()
                protectResult
            },
            bind = { network, fd ->
                calls += "bind:$network:$fd"
                assertEquals(advertised, network)
                duringBind?.invoke()
                bindResult
            },
            advertise = { network ->
                calls += "advertise:$network"
                if (publishResult) advertised = network
                publishResult
            }
        )
    }

    @Test
    fun `socket is protected before binding to the advertised network`() {
        val f = Fixture()
        assertTrue(f.binding.select("wifi"))
        assertTrue(f.binding.protectAndBind(17))
        assertEquals(listOf("advertise:wifi", "protect:17", "bind:wifi:17"), f.calls)
        assertEquals("wifi", f.binding.withSelection { it.network })
    }

    @Test
    fun `reselected same network is not the original AWG establishment generation`() {
        val f = Fixture()
        assertTrue(f.binding.select("wifi"))
        val startupSelection = f.binding.snapshot()
        assertTrue(f.binding.select(null))
        assertTrue(f.binding.select("wifi"))
        assertFalse(f.binding.withSelection { it == startupSelection })
    }

    @Test
    fun `protection failure prevents binding`() {
        val f = Fixture()
        f.binding.select("wifi")
        f.protectResult = false
        assertFalse(f.binding.protectAndBind(17))
        assertEquals(listOf("advertise:wifi", "protect:17"), f.calls)
    }

    @Test
    fun `binding failure rejects dial without a different network fallback`() {
        val f = Fixture()
        f.binding.select("cellular")
        f.bindResult = false
        assertFalse(f.binding.protectAndBind(18))
        assertEquals(listOf("advertise:cellular", "protect:18", "bind:cellular:18"), f.calls)
    }

    @Test
    fun `replacement during protection rejects old dial before bind`() {
        val f = Fixture()
        f.binding.select("wifi")
        f.duringProtect = { f.binding.select("cellular") }
        assertFalse(f.binding.protectAndBind(19))
        assertEquals(listOf("advertise:wifi", "protect:19", "advertise:cellular"), f.calls)
        f.duringProtect = null
        assertTrue(f.binding.protectAndBind(20))
        assertEquals("bind:cellular:20", f.calls.last())
    }

    @Test
    fun `replacement during binding rejects the now stale socket`() {
        val f = Fixture()
        f.binding.select("wifi")
        f.duringBind = { f.binding.select("cellular") }
        assertFalse(f.binding.protectAndBind(21))
        assertEquals("cellular", f.binding.snapshot().network)
    }

    @Test
    fun `stale generation is rejected even when same network returns`() {
        val f = Fixture()
        f.binding.select("wifi")
        val old = f.binding.snapshot()
        f.binding.select("cellular")
        f.binding.select("wifi")
        f.calls.clear()
        assertFalse(f.binding.protectAndBind(22, old))
        assertTrue(f.calls.isEmpty())
        assertTrue(f.binding.snapshot().generation > old.generation)
    }

    @Test
    fun `absent network and invalid descriptor do not reach platform callbacks`() {
        val f = Fixture()
        assertFalse(f.binding.protectAndBind(23))
        assertTrue(f.calls.isEmpty())
        f.binding.select("wifi")
        f.calls.clear()
        assertFalse(f.binding.protectAndBind(-1))
        assertTrue(f.calls.isEmpty())
    }

    @Test
    fun `selected loss blocks new sockets until advertised successor is selected`() {
        val f = Fixture()
        f.binding.select("wifi")
        val old = f.binding.snapshot()
        assertFalse(f.binding.lost("unused"))
        assertEquals(old, f.binding.snapshot())
        assertTrue(f.binding.lost("wifi"))
        assertNull(f.advertised)
        assertFalse(f.binding.protectAndBind(24))
        assertFalse(f.binding.protectAndBind(24, old))
        assertTrue(f.binding.select("cellular"))
        assertTrue(f.binding.protectAndBind(25))
        assertEquals("bind:cellular:25", f.calls.last())
    }

    @Test
    fun `rejected publication disables both the proposed and previous selection`() {
        val f = Fixture()
        f.binding.select("wifi")
        val old = f.binding.snapshot()
        f.publishResult = false
        assertFalse(f.binding.select("cellular"))
        assertNull(f.binding.snapshot().network)
        assertFalse(f.binding.protectAndBind(26))
        assertFalse(f.binding.protectAndBind(26, old))
        f.publishResult = true
        assertTrue(f.binding.select("cellular"))
        assertTrue(f.binding.protectAndBind(27))
    }

    @Test
    fun `reentrant publication cannot overwrite a newer selected generation`() {
        lateinit var binding: SelectedNetworkBinding<String>
        var advertised: String? = null
        binding = SelectedNetworkBinding(
            protect = { true },
            bind = { network, _ -> network == advertised },
            advertise = { network ->
                advertised = network
                if (network == "wifi") assertTrue(binding.select("cellular"))
                true
            }
        )
        assertFalse(binding.select("wifi"))
        assertEquals("cellular", binding.snapshot().network)
        assertEquals(advertised, binding.snapshot().network)
        assertTrue(binding.protectAndBind(29))
    }

    @Test
    fun `selection publication waits until in progress socket setup finishes`() {
        val enteredBind = CountDownLatch(1)
        val releaseBind = CountDownLatch(1)
        val replacementStarted = CountDownLatch(1)
        val replacementPublished = CountDownLatch(1)
        val calls = mutableListOf<String>()
        val binding = SelectedNetworkBinding<String>(
            protect = { calls += "protect"; true },
            bind = { network, _ ->
                calls += "bind:$network"
                enteredBind.countDown()
                assertTrue(releaseBind.await(5, TimeUnit.SECONDS))
                true
            },
            advertise = { network ->
                calls += "advertise:$network"
                if (network == "cellular") replacementPublished.countDown()
                true
            }
        )
        val workers = Executors.newFixedThreadPool(2)
        try {
            binding.select("wifi")
            val dial = workers.submit<Boolean> { binding.protectAndBind(28) }
            assertTrue(enteredBind.await(5, TimeUnit.SECONDS))
            val replacement = workers.submit<Boolean> {
                replacementStarted.countDown()
                binding.select("cellular")
            }
            assertTrue(replacementStarted.await(5, TimeUnit.SECONDS))
            assertFalse(replacementPublished.await(100, TimeUnit.MILLISECONDS))
            releaseBind.countDown()
            assertTrue(dial.get(5, TimeUnit.SECONDS))
            assertTrue(replacement.get(5, TimeUnit.SECONDS))
            assertEquals(listOf("advertise:wifi", "protect", "bind:wifi", "advertise:cellular"), calls)
            assertEquals("cellular", binding.snapshot().network)
        } finally {
            releaseBind.countDown()
            workers.shutdownNow()
            assertTrue(workers.awaitTermination(5, TimeUnit.SECONDS))
        }
    }
}
