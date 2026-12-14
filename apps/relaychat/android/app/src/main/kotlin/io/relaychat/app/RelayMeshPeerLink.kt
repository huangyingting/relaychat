package io.relaychat.app

import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore

/** Carries opaque Mesh chunks, not plaintext messages. Identity/crypto stay in the Mesh engine. */
internal class RelayMeshPeerLink(
    private val owner: InetAddress,
    private val interfaceName: String,
    private val server: Boolean,
    private val serviceId: String,
    private val dispatch: (() -> Unit) -> Unit,
    private val onFrame: (ByteArray) -> Unit,
    private val onClosed: () -> Unit
) : Closeable {
    private val workers = Executors.newFixedThreadPool(2)
    private val outbound = ArrayBlockingQueue<ByteArray>(128)
    private val inbound = Semaphore(32)
    private val address = InetSocketAddress(owner, 49317)
    @Volatile private var listener: ServerSocket? = null
    @Volatile private var socket: Socket? = null
    @Volatile var connected = false
        private set

    fun start() {
        workers.execute {
            try {
                val peer = if (server) accept() else connect()
                peer.use {
                    peer.tcpNoDelay = true
                    peer.soTimeout = 5000
                    val input = DataInputStream(peer.getInputStream())
                    val output = DataOutputStream(peer.getOutputStream())
                    // Match the advertised session before either side forwards any Mesh traffic.
                    val hello = "RelayMesh/1:$serviceId".toByteArray()
                    if (!server) output.write(hello)
                    val received = ByteArray(hello.size)
                    input.readFully(received)
                    if (!received.contentEquals(hello)) return@execute
                    if (server) output.write(hello)
                    peer.soTimeout = 0
                    workers.execute { writeFrames(output) }
                    connected = true
                    while (!workers.isShutdown) {
                        val size = input.readInt()
                        if (size !in 1..65536) break
                        val frame = ByteArray(size)
                        input.readFully(frame)
                        inbound.acquire()
                        dispatch {
                            inbound.release()
                            if (!workers.isShutdown) onFrame(frame)
                        }
                    }
                }
            } catch (_: Exception) {
                // Group loss and stop both unblock socket operations.
            } finally {
                connected = false
                dispatch(onClosed)
            }
        }
    }

    private fun accept(): Socket {
        return ServerSocket().use {
            listener = it
            if (workers.isShutdown) throw IOException()
            it.reuseAddress = true
            it.soTimeout = 30_000
            it.bind(address, 1)
            it.accept().also { peer -> socket = peer }
        }
    }

    private fun connect(): Socket {
        // DHCP assignment and the owner starting its listener can lag group formation.
        repeat(20) {
            val local = NetworkInterface.getByName(interfaceName)?.inetAddresses?.asSequence()
                ?.filterIsInstance<Inet4Address>()?.firstOrNull()
            if (local != null) {
                val peer = Socket()
                socket = peer
                try {
                    if (workers.isShutdown) throw IOException()
                    peer.bind(InetSocketAddress(local, 0))
                    peer.connect(address, 1500)
                    return peer
                } catch (_: IOException) {
                    peer.close()
                }
            }
            Thread.sleep(500)
        }
        throw IOException("Mesh owner unavailable")
    }

    private fun writeFrames(output: DataOutputStream) {
        try {
            while (!workers.isShutdown) {
                val frame = outbound.take()
                output.writeInt(frame.size)
                output.write(frame)
            }
        } catch (_: Exception) {
            runCatching { socket?.close() }
        }
    }

    fun send(bytes: ByteArray): Boolean =
        bytes.size in 1..65536 && connected && !workers.isShutdown && outbound.offer(bytes)

    override fun close() {
        connected = false
        workers.shutdownNow()
        runCatching { listener?.close() }
        runCatching { socket?.close() }
        outbound.clear()
    }
}
