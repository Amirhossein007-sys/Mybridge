package com.phonebridge.bridge_phone

import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.SSLSocketFactory

class MqttTlsClient(
    private val onMessage: (topic: String, payload: String) -> Unit,
    private val onStateChanged: (connected: Boolean) -> Unit
) {
    private val running = AtomicBoolean(false)
    private val connected = AtomicBoolean(false)
    private var workerThread: Thread? = null
    private var pingThread: Thread? = null
    private var socket: Socket? = null
    private var outStream: OutputStream? = null
    private val sendExecutor = Executors.newSingleThreadExecutor()
    private val packetIdGen = AtomicInteger(1)

    @Volatile private var host = "broker.emqx.io"
    @Volatile private var port = 8883
    @Volatile private var useTls = true
    @Volatile private var clientId = "pb_and"
    @Volatile private var subTopic = ""

    fun start(host: String, port: Int, useTls: Boolean, clientId: String, subscribeTopic: String) {
        this.host = host
        this.port = port
        this.useTls = useTls
        this.clientId = clientId
        this.subTopic = subscribeTopic

        if (running.getAndSet(true)) {
            reconnectNow()
            return
        }

        workerThread = Thread({
            var backoffMs = 3000L
            while (running.get()) {
                try {
                    connectAndLoop()
                    backoffMs = 3000L
                } catch (_: Exception) {
                } finally {
                    setConnected(false)
                    closeSocket()
                }
                if (!running.get()) break
                try {
                    Thread.sleep(backoffMs)
                } catch (_: InterruptedException) {
                    if (!running.get()) break
                }
                backoffMs = (backoffMs * 2).coerceAtMost(30_000L)
            }
        }, "MqttTlsWorker").apply {
            isDaemon = true
            start()
        }
    }

    fun reconnectNow() {
        closeSocket()
    }

    fun stop() {
        running.set(false)
        setConnected(false)
        closeSocket()
        workerThread?.interrupt()
        pingThread?.interrupt()
    }

    fun isConnected(): Boolean = connected.get()

    fun publish(topic: String, payload: String, qos: Int = 1): Boolean {
        if (!connected.get()) return false
        sendExecutor.submit {
            try {
                sendPublish(topic, payload.toByteArray(Charsets.UTF_8), qos)
            } catch (_: Exception) {
                closeSocket()
            }
        }
        return true
    }

    private fun setConnected(state: Boolean) {
        if (connected.getAndSet(state) != state) {
            onStateChanged(state)
        }
    }

    private fun closeSocket() {
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        socket = null
        outStream = null
    }

    private fun connectAndLoop() {
        val raw = if (useTls) {
            val s = SSLSocketFactory.getDefault().createSocket()
            s.connect(InetSocketAddress(host, port), 15_000)
            s
        } else {
            val s = Socket()
            s.connect(InetSocketAddress(host, port), 15_000)
            s
        }
        raw.soTimeout = 150_000
        raw.tcpNoDelay = true
        socket = raw
        val out = raw.getOutputStream()
        outStream = out
        val input = DataInputStream(raw.getInputStream())

        sendConnect(out)

        // Read CONNACK
        val fh = input.readUnsignedByte()
        val remLen = readRemainingLength(input)
        val connackPayload = ByteArray(remLen)
        input.readFully(connackPayload)
        if ((fh and 0xF0) != 0x20 || connackPayload.size < 2 || connackPayload[1].toInt() != 0) {
            throw IllegalStateException("MQTT CONNACK rejected")
        }

        // Subscribe to incoming commands topic
        if (subTopic.isNotBlank()) {
            sendSubscribe(out, subTopic)
        }
        setConnected(true)

        // Keepalive thread (90s interval to minimize radio wakeups & battery drain)
        pingThread?.interrupt()
        val keepaliveSocket = raw
        pingThread = Thread({
            while (running.get() && connected.get() && socket === keepaliveSocket) {
                try {
                    Thread.sleep(90_000)
                    if (running.get() && connected.get() && socket === keepaliveSocket) {
                        sendRaw(byteArrayOf(0xC0.toByte(), 0x00))
                    }
                } catch (_: InterruptedException) {
                    break
                } catch (_: Exception) {
                    closeSocket()
                    break
                }
            }
        }, "MqttPing").apply {
            isDaemon = true
            start()
        }

        while (running.get() && !raw.isClosed) {
            val header = input.readUnsignedByte()
            val packetType = (header ushr 4) and 0x0F
            val qos = (header ushr 1) and 0x03
            val length = readRemainingLength(input)
            val body = ByteArray(length)
            if (length > 0) {
                input.readFully(body)
            }

            if (packetType == 3) { // PUBLISH
                var offset = 0
                if (body.size < 2) continue
                val topicLen = ((body[0].toInt() and 0xFF) shl 8) or (body[1].toInt() and 0xFF)
                offset += 2
                if (offset + topicLen > body.size) continue
                val topic = String(body, offset, topicLen, Charsets.UTF_8)
                offset += topicLen

                var pktId = 0
                if (qos > 0) {
                    if (offset + 2 > body.size) continue
                    pktId = ((body[offset].toInt() and 0xFF) shl 8) or (body[offset + 1].toInt() and 0xFF)
                    offset += 2
                }
                val msg = String(body, offset, body.size - offset, Charsets.UTF_8)
                if (qos == 1) {
                    sendPuback(pktId)
                }
                onMessage(topic, msg)
            }
        }
    }

    private fun sendConnect(out: OutputStream) {
        val varHeader = ByteArrayOutputStream()
        // Protocol Name "MQTT"
        writeMqttString(varHeader, "MQTT")
        varHeader.write(0x04) // MQTT 3.1.1
        varHeader.write(0x02) // Clean session = true
        val keepAlive = 120
        varHeader.write((keepAlive ushr 8) and 0xFF)
        varHeader.write(keepAlive and 0xFF)
        writeMqttString(varHeader, clientId)

        val payload = varHeader.toByteArray()
        val packet = ByteArrayOutputStream()
        packet.write(0x10) // CONNECT
        writeRemainingLength(packet, payload.size)
        packet.write(payload)
        out.write(packet.toByteArray())
        out.flush()
    }

    private fun sendSubscribe(out: OutputStream, topic: String) {
        val body = ByteArrayOutputStream()
        val pid = nextPacketId()
        body.write((pid ushr 8) and 0xFF)
        body.write(pid and 0xFF)
        writeMqttString(body, topic)
        body.write(0x01) // QoS 1

        val bytes = body.toByteArray()
        val packet = ByteArrayOutputStream()
        packet.write(0x82) // SUBSCRIBE QoS 1
        writeRemainingLength(packet, bytes.size)
        packet.write(bytes)
        out.write(packet.toByteArray())
        out.flush()
    }

    private fun sendPublish(topic: String, payloadBytes: ByteArray, qos: Int) {
        val body = ByteArrayOutputStream()
        writeMqttString(body, topic)
        if (qos > 0) {
            val pid = nextPacketId()
            body.write((pid ushr 8) and 0xFF)
            body.write(pid and 0xFF)
        }
        body.write(payloadBytes)

        val bytes = body.toByteArray()
        val packet = ByteArrayOutputStream()
        val flags = if (qos == 1) 0x32 else 0x30
        packet.write(flags)
        writeRemainingLength(packet, bytes.size)
        packet.write(bytes)
        sendRaw(packet.toByteArray())
    }

    private fun sendPuback(packetId: Int) {
        sendExecutor.submit {
            try {
                sendRaw(
                    byteArrayOf(
                        0x40,
                        0x02,
                        ((packetId ushr 8) and 0xFF).toByte(),
                        (packetId and 0xFF).toByte()
                    )
                )
            } catch (_: Exception) {
            }
        }
    }

    @Synchronized
    private fun sendRaw(data: ByteArray) {
        val out = outStream ?: return
        out.write(data)
        out.flush()
    }

    private fun nextPacketId(): Int {
        val id = packetIdGen.getAndIncrement()
        return if (id >= 65535) {
            packetIdGen.set(1)
            1
        } else {
            id
        }
    }

    private fun writeMqttString(out: ByteArrayOutputStream, text: String) {
        val b = text.toByteArray(Charsets.UTF_8)
        out.write((b.size ushr 8) and 0xFF)
        out.write(b.size and 0xFF)
        out.write(b)
    }

    private fun writeRemainingLength(out: ByteArrayOutputStream, length: Int) {
        var x = length
        do {
            var encodedByte = x % 128
            x /= 128
            if (x > 0) {
                encodedByte = encodedByte or 0x80
            }
            out.write(encodedByte)
        } while (x > 0)
    }

    private fun readRemainingLength(input: DataInputStream): Int {
        var multiplier = 1
        var value = 0
        var count = 0
        do {
            val encoded = input.readUnsignedByte()
            value += (encoded and 127) * multiplier
            multiplier *= 128
            count++
            if (count > 4) throw IllegalStateException("Malformed MQTT remaining length")
        } while ((encoded and 128) != 0)
        return value
    }
}
