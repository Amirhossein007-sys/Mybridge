package com.phonebridge.bridge_phone

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import androidx.core.content.ContextCompat
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class BleGattServer(
    private val context: Context,
    private val onClientMessage: (String) -> Unit,
    private val onClientCountChanged: (Int) -> Unit
) {
    companion object {
        val SERVICE_UUID: UUID = UUID.fromString("a7b30001-4c2d-4f1a-9e8b-1c2d3e4f5a6b")
        val TX_CHAR_UUID: UUID = UUID.fromString("a7b30002-4c2d-4f1a-9e8b-1c2d3e4f5a6b")
        val RX_CHAR_UUID: UUID = UUID.fromString("a7b30003-4c2d-4f1a-9e8b-1c2d3e4f5a6b")
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }

    private val running = AtomicBoolean(false)
    private var bluetoothManager: BluetoothManager? = null
    private var gattServer: BluetoothGattServer? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var txCharacteristic: BluetoothGattCharacteristic? = null

    private val subscribedDevices = ConcurrentHashMap<String, BluetoothDevice>()
    private val deviceMtus = ConcurrentHashMap<String, Int>()
    private val rxAssembly = ConcurrentHashMap<String, RxState>()
    private val txExecutor = Executors.newSingleThreadExecutor()
    private val msgCounter = AtomicInteger(1)
    private var notifyLatch: CountDownLatch? = null

    private class RxState(val totalChunks: Int) {
        val chunks = arrayOfNulls<ByteArray>(totalChunks)
        var received = 0
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {}
        override fun onStartFailure(errorCode: Int) {}
    }

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                subscribedDevices.remove(device.address)
                deviceMtus.remove(device.address)
                onClientCountChanged(subscribedDevices.size)
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            deviceMtus[device.address] = mtu.coerceIn(23, 512)
        }

        @SuppressLint("MissingPermission")
        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (descriptor.uuid == CCCD_UUID) {
                val enable = value != null && value.isNotEmpty() &&
                    (value[0].toInt() and 0x01) != 0
                if (enable) {
                    subscribedDevices[device.address] = device
                } else {
                    subscribedDevices.remove(device.address)
                }
                onClientCountChanged(subscribedDevices.size)
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                }
            } else if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onDescriptorReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            descriptor: BluetoothGattDescriptor
        ) {
            val enabled = subscribedDevices.containsKey(device.address)
            val valBytes = if (enabled) {
                BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            } else {
                BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
            }
            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, valBytes)
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (characteristic.uuid == RX_CHAR_UUID && value != null && value.size >= 4) {
                handleIncomingChunk(device.address, value)
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                }
            } else if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            notifyLatch?.countDown()
        }
    }

    private fun hasBlePermissions(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED &&
                ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_ADVERTISE) == PackageManager.PERMISSION_GRANTED
        } else {
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH) == PackageManager.PERMISSION_GRANTED &&
                ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_ADMIN) == PackageManager.PERMISSION_GRANTED
        }
    }

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.get()) return true
        if (!hasBlePermissions()) return false

        return try {
            val mgr = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return false
            val adapter: BluetoothAdapter = mgr.adapter ?: return false
            if (!adapter.isEnabled) return false

            bluetoothManager = mgr
            val server = mgr.openGattServer(context, gattCallback) ?: return false

            val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            val tx = BluetoothGattCharacteristic(
                TX_CHAR_UUID,
                BluetoothGattCharacteristic.PROPERTY_NOTIFY or BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ
            )
            val cccd = BluetoothGattDescriptor(
                CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
            )
            tx.addDescriptor(cccd)

            val rx = BluetoothGattCharacteristic(
                RX_CHAR_UUID,
                BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                BluetoothGattCharacteristic.PERMISSION_WRITE
            )
            service.addCharacteristic(tx)
            service.addCharacteristic(rx)
            server.addService(service)

            txCharacteristic = tx
            gattServer = server

            val adv = adapter.bluetoothLeAdvertiser
            if (adv != null) {
                val settings = AdvertiseSettings.Builder()
                    .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                    .setConnectable(true)
                    .setTimeout(0)
                    .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                    .build()
                val data = AdvertiseData.Builder()
                    .setIncludeDeviceName(false)
                    .addServiceUuid(ParcelUuid(SERVICE_UUID))
                    .build()
                val scanResp = AdvertiseData.Builder()
                    .setIncludeDeviceName(true)
                    .build()
                adv.startAdvertising(settings, data, scanResp, advertiseCallback)
                advertiser = adv
            }

            running.set(true)
            true
        } catch (_: Exception) {
            stop()
            false
        }
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        running.set(false)
        try {
            if (hasBlePermissions()) {
                advertiser?.stopAdvertising(advertiseCallback)
                gattServer?.close()
            }
        } catch (_: Exception) {
        } finally {
            advertiser = null
            gattServer = null
            txCharacteristic = null
            subscribedDevices.clear()
            deviceMtus.clear()
            rxAssembly.clear()
            onClientCountChanged(0)
        }
    }

    fun connectedCount(): Int = subscribedDevices.size

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    fun broadcast(text: String): Int {
        if (!running.get() || subscribedDevices.isEmpty() || !hasBlePermissions()) return 0
        val devices = subscribedDevices.values.toList()
        val payload = text.toByteArray(Charsets.UTF_8)
        val msgId = (msgCounter.getAndIncrement() and 0xFF).toByte()

        txExecutor.submit {
            val server = gattServer ?: return@submit
            val tx = txCharacteristic ?: return@submit

            for (device in devices) {
                val mtu = deviceMtus[device.address] ?: 23
                val maxChunkData = (mtu - 3 - 4).coerceIn(16, 480)
                val totalChunks = ((payload.size + maxChunkData - 1) / maxChunkData).coerceAtLeast(1)
                if (totalChunks > 250) continue

                for (idx in 0 until totalChunks) {
                    val start = idx * maxChunkData
                    val end = minOf(start + maxChunkData, payload.size)
                    val chunkLen = end - start
                    val packet = ByteArray(4 + chunkLen)
                    packet[0] = msgId
                    packet[1] = idx.toByte()
                    packet[2] = totalChunks.toByte()
                    packet[3] = 0
                    System.arraycopy(payload, start, packet, 4, chunkLen)

                    val latch = CountDownLatch(1)
                    notifyLatch = latch

                    val sentOk = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        server.notifyCharacteristicChanged(device, tx, false, packet) == BluetoothStatusCodes.SUCCESS
                    } else {
                        tx.value = packet
                        server.notifyCharacteristicChanged(device, tx, false)
                    }
                    if (sentOk) {
                        try {
                            latch.await(350, TimeUnit.MILLISECONDS)
                        } catch (_: InterruptedException) {
                        }
                    }
                }
            }
        }
        return devices.size
    }

    private fun handleIncomingChunk(address: String, packet: ByteArray) {
        val msgId = packet[0].toInt() and 0xFF
        val idx = packet[1].toInt() and 0xFF
        val total = packet[2].toInt() and 0xFF
        if (total <= 0 || idx >= total || total > 250) return

        val key = "${address}_$msgId"
        val state = rxAssembly.getOrPut(key) { RxState(total) }
        if (state.totalChunks != total) {
            rxAssembly.remove(key)
            return
        }
        if (state.chunks[idx] == null) {
            val chunk = ByteArray(packet.size - 4)
            System.arraycopy(packet, 4, chunk, 0, chunk.size)
            state.chunks[idx] = chunk
            state.received++
        }
        if (state.received == total) {
            rxAssembly.remove(key)
            val baos = ByteArrayOutputStream()
            for (c in state.chunks) {
                if (c != null) baos.write(c)
            }
            val msg = String(baos.toByteArray(), Charsets.UTF_8)
            onClientMessage(msg)
        }
    }
}
