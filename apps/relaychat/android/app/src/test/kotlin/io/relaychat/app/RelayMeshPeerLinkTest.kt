package io.relaychat.app

import java.net.InetAddress
import java.net.NetworkInterface
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class RelayMeshPeerLinkTest {
    private val local = InetAddress.getByName("127.0.0.1")
    private val iface = NetworkInterface.getByInetAddress(local).name
    private val received = LinkedBlockingQueue<ByteArray>()
    private val closed = CountDownLatch(1)

    private fun peer(
        server: Boolean,
        id: String = "test",
        secret: String = "shared-test-secret"
    ) = RelayMeshPeerLink(
        local, iface, server, id, { it() }, { received.add(it) }, { closed.countDown() },
        sessionSecret = secret
    )

    @Test fun exchangesDistinctFramesInBothDirectionsAndRejectsAfterClose() {
        peer(true).use { owner ->
            assertFalse(owner.send(byteArrayOf(42)))
            owner.start()
            peer(false).use { client ->
                client.start()
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
                while ((!owner.connected || !client.connected) && System.nanoTime() < deadline) {
                    Thread.sleep(10)
                }
                val payload = ByteArray(65536) { it.toByte() }
                assertFalse(client.send(byteArrayOf()))
                assertFalse(client.send(ByteArray(65537)))
                assertTrue(client.send(payload))
                assertTrue(client.send(byteArrayOf(42)))
                assertArrayEquals(payload, received.poll(3, TimeUnit.SECONDS))
                assertArrayEquals(byteArrayOf(42), received.poll(3, TimeUnit.SECONDS))
                assertTrue(owner.send(byteArrayOf(1)))
                assertArrayEquals(byteArrayOf(1), received.poll(3, TimeUnit.SECONDS))
            }
            owner.close()
            assertFalse(owner.send(byteArrayOf(42)))
        }
    }

    @Test fun mismatchedDiscoverySessionsNeverExchangeFrames() {
        peer(true).use { owner ->
            owner.start()
            peer(false, "oops").use { client ->
                client.start()
                assertTrue(closed.await(5, TimeUnit.SECONDS))
                assertFalse(owner.connected)
                assertFalse(client.connected)
                assertTrue(received.isEmpty())
            }
        }
    }

    @Test fun mismatchedPairingSecretFailsHmacHandshake() {
        val ownerClosed = CountDownLatch(1)
        val owner = RelayMeshPeerLink(
            local, iface, true, "shared-svc", { it() }, { received.add(it) },
            { ownerClosed.countDown() }, sessionSecret = "secret-alpha"
        )
        val client = RelayMeshPeerLink(
            local, iface, false, "shared-svc", { it() }, { received.add(it) },
            { closed.countDown() }, sessionSecret = "secret-wrong"
        )
        owner.use { o ->
            o.start()
            client.use { c ->
                c.start()
                assertTrue(closed.await(5, TimeUnit.SECONDS))
                assertTrue(ownerClosed.await(5, TimeUnit.SECONDS))
                assertFalse(o.connected)
                assertFalse(c.connected)
                assertTrue(received.isEmpty())
            }
        }
    }

    @Test fun emptyOrShortPairingSecretFailsClosed() {
        val emptyClosed = CountDownLatch(1)
        val shortClosed = CountDownLatch(1)
        RelayMeshPeerLink(
            local, iface, true, "shared-svc", { it() }, { received.add(it) },
            { emptyClosed.countDown() }, sessionSecret = ""
        ).use { link ->
            link.start()
            assertTrue(emptyClosed.await(2, TimeUnit.SECONDS))
            assertFalse(link.connected)
        }
        RelayMeshPeerLink(
            local, iface, false, "shared-svc", { it() }, { received.add(it) },
            { shortClosed.countDown() }, sessionSecret = "1234567"
        ).use { link ->
            link.start()
            assertTrue(shortClosed.await(2, TimeUnit.SECONDS))
            assertFalse(link.connected)
        }
    }
}
