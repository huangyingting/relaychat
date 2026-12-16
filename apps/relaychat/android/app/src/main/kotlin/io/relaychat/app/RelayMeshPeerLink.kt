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
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Carries opaque Mesh chunks, not plaintext messages. Identity/crypto stay in the Mesh engine. */
internal class RelayMeshPeerLink(
    private val owner: InetAddress,
    private val interfaceName: String,
    private val server: Boolean,
    private val serviceId: String,
    private val dispatch: (() -> Unit) -> Unit,
    private val onFrame: (ByteArray) -> Unit,
    private val onClosed: () -> Unit,
    private val sessionSecret: String = ""
) : Closeable {
    private val workers = Executors.newFixedThreadPool(2)
    private val outbound = ArrayBlockingQueue<ByteArray>(128)
    private val inbound = Semaphore(32)
    private val address = InetSocketAddress(owner, 49317)
    @Volatile private var listener: ServerSocket? = null
    @Volatile private var socket: Socket? = null
    @Volatile var connected = false
        private set

    private fun handshakeKey(): ByteArray =
        MessageDigest.getInstance("SHA-256")
            .digest("RelayMesh/2:$serviceId:$sessionSecret".toByteArray(Charsets.UTF_8))

    private fun computeAuthTag(
        key: ByteArray,
        clientNonce: ByteArray,
        serverNonce: ByteArray,
        role: String
    ): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        mac.update(clientNonce)
        mac.update(serverNonce)
        mac.update(role.toByteArray(Charsets.UTF_8))
        return mac.doFinal()
    }

    fun start() {
        if (sessionSecret.trim().length < 8) {
            dispatch(onClosed)
            return
        }
        workers.execute {
            try {
                val peer = if (server) accept() else connect()
                peer.use {
                    peer.tcpNoDelay = true
                    peer.soTimeout = 5000
                    val input = DataInputStream(peer.getInputStream())
                    val output = DataOutputStream(peer.getOutputStream())
                    // Mutual challenge-response HMAC-SHA256 handshake bound to serviceId +
                    // optional pairing secret (replaces replayable plaintext hello, Alert #14).
                    val rng = SecureRandom()
                    val key = handshakeKey()
                    val localNonce = ByteArray(32).also { rng.nextBytes(it) }
                    val remoteNonce = ByteArray(32)
                    if (!server) {
                        output.write(localNonce)
                        output.flush()
                        input.readFully(remoteNonce)
                        val serverTag = ByteArray(32)
                        input.readFully(serverTag)
                        val expectedServerTag = computeAuthTag(key, localNonce, remoteNonce, "server")
                        if (!MessageDigest.isEqual(serverTag, expectedServerTag)) return@execute
                        val clientTag = computeAuthTag(key, localNonce, remoteNonce, "client")
                        output.write(clientTag)
                        output.flush()
                    } else {
                        input.readFully(remoteNonce)
                        output.write(localNonce)
                        val serverTag = computeAuthTag(key, remoteNonce, localNonce, "server")
                        output.write(serverTag)
                        output.flush()
                        val clientTag = ByteArray(32)
                        input.readFully(clientTag)
                        val expectedClientTag = computeAuthTag(key, remoteNonce, localNonce, "client")
                        if (!MessageDigest.isEqual(clientTag, expectedClientTag)) return@execute
                    }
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
