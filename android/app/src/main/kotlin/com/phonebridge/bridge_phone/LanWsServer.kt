package com.phonebridge.bridge_phone

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Base64
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class LanWsServer(
    private val context: Context,
    private val onClientMessage: (String) -> Unit,
    private val onClientCountChanged: (Int) -> Unit
) {
    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null
    private var pingThread: Thread? = null
    private val clientPool: ExecutorService = Executors.newCachedThreadPool()
    private val clients = CopyOnWriteArrayList<ClientSession>()

    private var nsdManager: NsdManager? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var currentPort: Int = 8765

    private class ClientSession(
        val socket: Socket,
        val out: OutputStream
    ) {
        @Synchronized
        fun sendFrame(opcode: Int, payload: ByteArray): Boolean {
            return try {
                val frame = ByteArrayOutputStream()
                frame.write(0x80 or (opcode and 0x0F))
                val len = payload.size
                when {
                    len <= 125 -> frame.write(len)
                    len <= 65535 -> {
                        frame.write(126)
                        frame.write((len ushr 8) and 0xFF)
                        frame.write(len and 0xFF)
                    }
                    else -> {
                        frame.write(127)
                        val l = len.toLong()
                        for (shift in 56 downTo 0 step 8) {
                            frame.write(((l ushr shift) and 0xFF).toInt())
                        }
                    }
                }
                frame.write(payload)
                out.write(frame.toByteArray())
                out.flush()
                true
            } catch (_: Exception) {
                false
            }
        }

        fun closeQuietly() {
            try {
                socket.close()
            } catch (_: Exception) {
            }
        }
    }

    fun start(port: Int, bridgeId: String) {
        if (running.getAndSet(true)) return
        currentPort = port
        try {
            val ss = ServerSocket()
            ss.reuseAddress = true
            ss.bind(InetSocketAddress("0.0.0.0", port))
            serverSocket = ss

            acceptThread = Thread({
                while (running.get()) {
                    try {
                        val sock = ss.accept()
                        sock.tcpNoDelay = true
                        clientPool.submit { handleClient(sock) }
                    } catch (_: IOException) {
                        if (!running.get()) break
                    }
                }
            }, "LanWsAccept").apply {
                isDaemon = true
                start()
            }

            pingThread = Thread({
                while (running.get()) {
                    try {
                        Thread.sleep(45_000)
                    } catch (_: InterruptedException) {
                        break
                    }
                    if (!running.get() || clients.isEmpty()) continue
                    val dead = mutableListOf<ClientSession>()
                    for (c in clients) {
                        if (!c.sendFrame(0x9, byteArrayOf())) {
                            dead.add(c)
                        }
                    }
                    if (dead.isNotEmpty()) {
                        dead.forEach {
                            clients.remove(it)
                            it.closeQuietly()
                        }
                        onClientCountChanged(clients.size)
                    }
                }
            }, "LanWsPing").apply {
                isDaemon = true
                start()
            }

            registerNsd(port, bridgeId)
        } catch (_: Exception) {
            running.set(false)
        }
    }

    fun stop() {
        if (!running.getAndSet(false)) return
        unregisterNsd()
        try {
            serverSocket?.close()
        } catch (_: Exception) {
        }
        serverSocket = null
        clients.forEach { it.closeQuietly() }
        clients.clear()
        onClientCountChanged(0)
        acceptThread?.interrupt()
        pingThread?.interrupt()
    }

    fun connectedCount(): Int = clients.size

    fun broadcast(text: String): Int {
        val bytes = text.toByteArray(Charsets.UTF_8)
        var sent = 0
        val dead = mutableListOf<ClientSession>()
        for (c in clients) {
            if (c.sendFrame(0x1, bytes)) {
                sent++
            } else {
                dead.add(c)
            }
        }
        if (dead.isNotEmpty()) {
            dead.forEach {
                clients.remove(it)
                it.closeQuietly()
            }
            onClientCountChanged(clients.size)
        }
        return sent
    }

    private fun handleClient(socket: Socket) {
        var session: ClientSession? = null
        try {
            socket.soTimeout = 0
            val rawIn = BufferedInputStream(socket.getInputStream())
            val out = socket.getOutputStream()

            val headers = readHttpHeaders(rawIn) ?: run {
                socket.close()
                return
            }

            val wsKey = headers["sec-websocket-key"]
            if (wsKey == null) {
                val body = """{"status":"ok","app":"PhoneBridge","port":$currentPort}"""
                val resp = "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: application/json\r\n" +
                    "Content-Length: ${body.toByteArray(Charsets.UTF_8).size}\r\n" +
                    "Connection: close\r\n\r\n" +
                    body
                out.write(resp.toByteArray(Charsets.UTF_8))
                out.flush()
                socket.close()
                return
            }

            val acceptRaw = (wsKey.trim() + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                .toByteArray(Charsets.US_ASCII)
            val sha1 = MessageDigest.getInstance("SHA-1").digest(acceptRaw)
            val acceptB64 = Base64.encodeToString(sha1, Base64.NO_WRAP)

            val handshake = "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: $acceptB64\r\n\r\n"
            out.write(handshake.toByteArray(Charsets.US_ASCII))
            out.flush()

            val created = ClientSession(socket, out)
            session = created
            clients.add(created)
            onClientCountChanged(clients.size)

            val dataIn = DataInputStream(rawIn)
            val fragBuffer = ByteArrayOutputStream()
            var fragOpcode = -1

            while (running.get() && !socket.isClosed) {
                val b0 = dataIn.readUnsignedByte()
                val b1 = dataIn.readUnsignedByte()

                val fin = (b0 and 0x80) != 0
                val opcode = b0 and 0x0F
                val masked = (b1 and 0x80) != 0
                var len = (b1 and 0x7F).toLong()

                if (len == 126L) {
                    len = dataIn.readUnsignedShort().toLong()
                } else if (len == 127L) {
                    len = dataIn.readLong()
                }

                if (len < 0 || len > 4 * 1024 * 1024) {
                    break
                }

                val maskKey = if (masked) {
                    ByteArray(4).also { dataIn.readFully(it) }
                } else {
                    null
                }

                val payload = ByteArray(len.toInt())
                dataIn.readFully(payload)
                if (maskKey != null) {
                    for (i in payload.indices) {
                        payload[i] = (payload[i].toInt() xor maskKey[i % 4].toInt()).toByte()
                    }
                }

                when (opcode) {
                    0x8 -> {
                        // Close frame
                        created.sendFrame(0x8, byteArrayOf())
                        break
                    }
                    0x9 -> {
                        // Ping -> Pong
                        created.sendFrame(0xA, payload)
                    }
                    0xA -> {
                        // Pong ignore
                    }
                    0x1, 0x2 -> {
                        if (fin) {
                            onClientMessage(String(payload, Charsets.UTF_8))
                        } else {
                            fragBuffer.reset()
                            fragBuffer.write(payload)
                            fragOpcode = opcode
                        }
                    }
                    0x0 -> {
                        if (fragOpcode != -1) {
                            fragBuffer.write(payload)
                            if (fin) {
                                val full = fragBuffer.toByteArray()
                                fragBuffer.reset()
                                fragOpcode = -1
                                onClientMessage(String(full, Charsets.UTF_8))
                            }
                        }
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            session?.let {
                clients.remove(it)
                it.closeQuietly()
                onClientCountChanged(clients.size)
            } ?: try {
                socket.close()
            } catch (_: Exception) {
            }
        }
    }

    private fun readHttpHeaders(input: BufferedInputStream): Map<String, String>? {
        val sb = StringBuilder()
        var prev = 0
        var count = 0
        while (count < 16384) {
            val b = input.read()
            if (b == -1) return null
            sb.append(b.toChar())
            count++
            if (sb.endsWith("\r\n\r\n")) break
            prev = b
        }
        val lines = sb.toString().split("\r\n")
        if (lines.isEmpty()) return null
        val map = HashMap<String, String>()
        for (i in 1 until lines.size) {
            val idx = lines[i].indexOf(':')
            if (idx > 0) {
                val k = lines[i].substring(0, idx).trim().lowercase()
                val v = lines[i].substring(idx + 1).trim()
                map[k] = v
            }
        }
        return map
    }

    private fun registerNsd(port: Int, bridgeId: String) {
        try {
            val mgr = context.getSystemService(Context.NSD_SERVICE) as NsdManager
            nsdManager = mgr
            val info = NsdServiceInfo().apply {
                serviceName = "PhoneBridge-${bridgeId.takeLast(4)}"
                serviceType = "_phonebridge._tcp."
                setPort(port)
                setAttribute("bridgeId", bridgeId)
            }
            val listener = object : NsdManager.RegistrationListener {
                override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {}
                override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
                override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {}
                override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
            }
            registrationListener = listener
            mgr.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (_: Exception) {
        }
    }

    private fun unregisterNsd() {
        try {
            val mgr = nsdManager
            val listener = registrationListener
            if (mgr != null && listener != null) {
                mgr.unregisterService(listener)
            }
        } catch (_: Exception) {
        } finally {
            registrationListener = null
        }
    }
}
