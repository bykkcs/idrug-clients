package pw.idrug.connections.network

import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlinx.coroutines.*
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.Assert.*
import org.junit.Test

class CancellableHttpTest {
    private class Server(private val handle: (Socket) -> Unit) : AutoCloseable {
        private val listener = ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress())
        val accepted = CountDownLatch(1)
        @Volatile private var socket: Socket? = null
        val url = "http://127.0.0.1:${listener.localPort}/"
        private val worker = thread(isDaemon = true) {
            runCatching {
                listener.accept().use { connection ->
                    socket = connection
                    val reader = connection.getInputStream().bufferedReader()
                    while (!reader.readLine().isNullOrEmpty()) Unit
                    accepted.countDown()
                    handle(connection)
                }
            }
        }
        override fun close() { socket?.close(); listener.close(); worker.join(1000) }
    }

    @Test fun `cancellation interrupts waiting for response headers`() = runBlocking {
        Server { it.getInputStream().read() }.use { server ->
            val client = OkHttpClient.Builder().callTimeout(30, TimeUnit.SECONDS).build()
            val call = client.newCall(Request.Builder().url(server.url).build())
            val job = launch { call.withCancellableResponse { it.body.string() } }
            withContext(Dispatchers.IO) { assertTrue(server.accepted.await(3, TimeUnit.SECONDS)) }
            withTimeout(2000) { job.cancelAndJoin() }
            assertTrue(call.isCanceled())
        }
    }

    @Test fun `cancellation remains wired while consuming a slow body`() = runBlocking {
        val bodyStarted = CountDownLatch(1)
        Server { socket ->
            socket.getOutputStream().apply {
                write("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\nx".toByteArray()); flush()
            }
            socket.getInputStream().read()
        }.use { server ->
            val call = OkHttpClient().newCall(Request.Builder().url(server.url).build())
            val job = launch { call.withCancellableResponse { bodyStarted.countDown(); it.body.string() } }
            withContext(Dispatchers.IO) { assertTrue(bodyStarted.await(3, TimeUnit.SECONDS)) }
            withTimeout(2000) { job.cancelAndJoin() }
            assertTrue(call.isCanceled())
        }
    }

    @Test fun `overall call timeout stops a body that keeps satisfying read timeout`() = runBlocking {
        Server { socket ->
            val output = socket.getOutputStream()
            output.write("HTTP/1.1 200 OK\r\nContent-Length: 10000\r\n\r\n".toByteArray())
            repeat(10000) { output.write(120); output.flush(); Thread.sleep(20) }
        }.use { server ->
            val client = OkHttpClient.Builder().callTimeout(300, TimeUnit.MILLISECONDS)
                .readTimeout(2, TimeUnit.SECONDS).build()
            val call = client.newCall(Request.Builder().url(server.url).build())
            val outcome = runCatching { withTimeout(3000) { call.withCancellableResponse { it.body.string() } } }
            assertTrue(outcome.exceptionOrNull() is java.io.IOException)
        }
    }

    @Test fun `success consumes and closes response`() = runBlocking {
        Server { socket -> socket.getOutputStream().apply {
            write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".toByteArray()); flush()
        } }.use { server ->
            val call = OkHttpClient().newCall(Request.Builder().url(server.url).build())
            assertEquals("ok", call.withCancellableResponse { it.body.string() })
        }
    }
}
