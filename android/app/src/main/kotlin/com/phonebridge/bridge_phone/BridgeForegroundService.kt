package com.phonebridge.bridge_phone

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.telephony.PhoneStateListener
import android.telephony.TelephonyCallback
import android.telephony.TelephonyManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import org.json.JSONObject
import java.util.Collections
import java.util.UUID
import java.util.concurrent.Executors

class BridgeForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "phone_bridge_gateway_channel"
        const val NOTIF_ID = 4102

        const val ACTION_START = "com.phonebridge.START_GATEWAY"
        const val ACTION_STOP = "com.phonebridge.STOP_GATEWAY"
        const val ACTION_SMS_INCOMING = "com.phonebridge.SMS_INCOMING"
        const val ACTION_CALL_STATE = "com.phonebridge.CALL_STATE"
        const val ACTION_SMS_STATUS = "com.phonebridge.SMS_STATUS"
        const val ACTION_RELOAD_CONFIG = "com.phonebridge.RELOAD_CONFIG"

        @Volatile
        var instance: BridgeForegroundService? = null

        @Volatile
        var uiEventSink: ((String) -> Unit)? = null

        @Volatile
        var isRunning: Boolean = false

        fun startGateway(context: Context) {
            BridgePrefs.setServiceEnabled(context, true)
            val intent = Intent(context, BridgeForegroundService::class.java).apply {
                action = ACTION_START
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stopGateway(context: Context) {
            BridgePrefs.setServiceEnabled(context, false)
            val intent = Intent(context, BridgeForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            context.startService(intent)
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val bgExecutor = Executors.newSingleThreadExecutor()

    private lateinit var lanServer: LanWsServer
    private lateinit var bleServer: BleGattServer
    private lateinit var mqttClient: MqttTlsClient

    private var telephonyCallback: Any? = null
    @Suppress("DEPRECATION")
    private var legacyPhoneListener: PhoneStateListener? = null

    private val seenInboundIds: MutableSet<String> = Collections.synchronizedSet(
        object : LinkedHashMap<String, Boolean>(256, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Boolean>?): Boolean {
                return size > 250
            }
        }.let { Collections.newSetFromMap(it) }
    )

    private var lastCallState: String = "IDLE"
    private var activeCallId: String? = null
    private var activeCallNumber: String = ""
    private var activeCallName: String = ""
    private var pendingBlankRingRunnable: Runnable? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        createNotificationChannel()

        lanServer = LanWsServer(
            context = this,
            onClientMessage = { raw -> handleEncryptedInbound(raw, "lan") },
            onClientCountChanged = {
                updateNotification()
                emitStatusToUi()
            }
        )

        bleServer = BleGattServer(
            context = this,
            onClientMessage = { raw -> handleEncryptedInbound(raw, "ble") },
            onClientCountChanged = {
                updateNotification()
                emitStatusToUi()
            }
        )

        mqttClient = MqttTlsClient(
            onMessage = { _, raw -> handleEncryptedInbound(raw, "mqtt") },
            onStateChanged = {
                updateNotification()
                emitStatusToUi()
            }
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopAllTransports()
                unregisterTelephonyWatcher()
                isRunning = false
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                emitStatusToUi()
                return START_NOT_STICKY
            }
            ACTION_SMS_INCOMING -> {
                ensureForegroundStarted()
                val address = intent.getStringExtra("address") ?: ""
                val body = intent.getStringExtra("body") ?: ""
                val timestamp = intent.getLongExtra("timestamp", System.currentTimeMillis())
                bgExecutor.submit { processIncomingSms(address, body, timestamp) }
            }
            ACTION_CALL_STATE -> {
                ensureForegroundStarted()
                val state = intent.getStringExtra("state") ?: "IDLE"
                val number = intent.getStringExtra("number") ?: ""
                handleCallStateChange(state, number)
            }
            ACTION_SMS_STATUS -> {
                ensureForegroundStarted()
                val messageId = intent.getStringExtra("messageId") ?: ""
                val status = intent.getStringExtra("status") ?: "sent"
                val detail = intent.getStringExtra("detail") ?: ""
                bgExecutor.submit {
                    val event = JSONObject().apply {
                        put("id", UUID.randomUUID().toString())
                        put("type", "sms_status")
                        put("messageId", messageId)
                        put("status", status)
                        put("detail", detail)
                        put("timestamp", System.currentTimeMillis())
                    }
                    dispatchToRemoteAndUi(event)
                }
            }
            ACTION_RELOAD_CONFIG -> {
                ensureForegroundStarted()
                restartTransports()
            }
            else -> {
                ensureForegroundStarted()
                if (!isRunning) {
                    isRunning = true
                    startAllTransports()
                    registerTelephonyWatcher()
                }
                emitStatusToUi()
            }
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        stopAllTransports()
        unregisterTelephonyWatcher()
        isRunning = false
        if (instance === this) {
            instance = null
        }
        super.onDestroy()
    }

    private fun ensureForegroundStarted() {
        val notification = buildNotification()
        val fgType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING
            if (hasBluetoothConnect()) {
                type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            }
            type
        } else {
            0
        }
        ServiceCompat.startForeground(this, NOTIF_ID, notification, fgType)
        if (!isRunning) {
            isRunning = true
            startAllTransports()
            registerTelephonyWatcher()
        }
    }

    private fun hasBluetoothConnect(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            ContextCompat.checkSelfPermission(this, Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "سرویس پل تماس (PhoneBridge)",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "همگام‌سازی زنده تماس و پیامک با آیفون"
                setShowBadge(false)
            }
            val nm = getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(channel)
        }
    }

    private fun buildNotification(): Notification {
        val cfg = BridgePrefs.ensurePairingConfig(this)
        val lanPort = cfg.optInt("lanPort", 8765)
        val lanCount = if (::lanServer.isInitialized) lanServer.connectedCount() else 0
        val bleCount = if (::bleServer.isInitialized) bleServer.connectedCount() else 0
        val mqttUp = if (::mqttClient.isInitialized) mqttClient.isConnected() else false

        val statusText = buildString {
            append("LAN:$lanPort ($lanCount)")
            append(" • BLE ($bleCount)")
            append(" • Cloud: ")
            append(if (mqttUp) "متصل" else "در انتظار")
        }

        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle("PhoneBridge فعال است")
            .setContentText(statusText)
            .setOngoing(true)
            .setContentIntent(pi)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun updateNotification() {
        if (!isRunning) return
        try {
            val nm = getSystemService(NotificationManager::class.java)
            nm.notify(NOTIF_ID, buildNotification())
        } catch (_: Exception) {
        }
    }

    private fun startAllTransports() {
        val cfg = BridgePrefs.ensurePairingConfig(this)
        val bridgeId = cfg.getString("bridgeId")
        val lanPort = cfg.getInt("lanPort")
        val mqttHost = cfg.getString("mqttHost")
        val mqttPort = cfg.getInt("mqttPort")
        val mqttTls = cfg.getBoolean("mqttUseTls")

        lanServer.start(lanPort, bridgeId)
        bleServer.start()
        mqttClient.start(
            host = mqttHost,
            port = mqttPort,
            useTls = mqttTls,
            clientId = "pb_and_${bridgeId.takeLast(6)}_${(System.currentTimeMillis() % 10000)}",
            subscribeTopic = "phonebridge/v1/$bridgeId/to_android"
        )
        updateNotification()
    }

    private fun stopAllTransports() {
        if (::lanServer.isInitialized) lanServer.stop()
        if (::bleServer.isInitialized) bleServer.stop()
        if (::mqttClient.isInitialized) mqttClient.stop()
    }

    fun restartTransports() {
        stopAllTransports()
        if (isRunning) {
            startAllTransports()
        }
        emitStatusToUi()
    }

    fun getStatusSnapshot(): Map<String, Any> {
        val cfg = BridgePrefs.ensurePairingConfig(this)
        return mapOf(
            "running" to isRunning,
            "lanClients" to if (::lanServer.isInitialized) lanServer.connectedCount() else 0,
            "bleClients" to if (::bleServer.isInitialized) bleServer.connectedCount() else 0,
            "mqttConnected" to if (::mqttClient.isInitialized) mqttClient.isConnected() else false,
            "lanPort" to cfg.optInt("lanPort", 8765),
            "ips" to PhoneHelper.getLocalIpAddresses(this),
            "forwardingActive" to BridgePrefs.isForwardingActive(this)
        )
    }

    private fun emitStatusToUi() {
        val statusEvent = JSONObject().apply {
            put("type", "service_status")
            put("status", JSONObject(getStatusSnapshot()))
        }.toString()
        mainHandler.post {
            uiEventSink?.invoke(statusEvent)
        }
    }

    private fun registerTelephonyWatcher() {
        if (!PhoneHelper.hasPermission(this, Manifest.permission.READ_PHONE_STATE)) return
        try {
            val tm = getSystemService(Context.TELEPHONY_SERVICE) as TelephonyManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val cb = object : TelephonyCallback(), TelephonyCallback.CallStateListener {
                    override fun onCallStateChanged(state: Int) {
                        val s = when (state) {
                            TelephonyManager.CALL_STATE_RINGING -> "RINGING"
                            TelephonyManager.CALL_STATE_OFFHOOK -> "OFFHOOK"
                            else -> "IDLE"
                        }
                        handleCallStateChange(s, "")
                    }
                }
                telephonyCallback = cb
                tm.registerTelephonyCallback(mainExecutor, cb)
            } else {
                @Suppress("DEPRECATION")
                val listener = object : PhoneStateListener() {
                    @Deprecated("Deprecated in Java")
                    override fun onCallStateChanged(state: Int, phoneNumber: String?) {
                        val s = when (state) {
                            TelephonyManager.CALL_STATE_RINGING -> "RINGING"
                            TelephonyManager.CALL_STATE_OFFHOOK -> "OFFHOOK"
                            else -> "IDLE"
                        }
                        handleCallStateChange(s, phoneNumber ?: "")
                    }
                }
                legacyPhoneListener = listener
                @Suppress("DEPRECATION")
                tm.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
            }
        } catch (_: Exception) {
        }
    }

    @Suppress("DEPRECATION")
    private fun unregisterTelephonyWatcher() {
        try {
            val tm = getSystemService(Context.TELEPHONY_SERVICE) as TelephonyManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                (telephonyCallback as? TelephonyCallback)?.let { tm.unregisterTelephonyCallback(it) }
                telephonyCallback = null
            } else {
                legacyPhoneListener?.let { tm.listen(it, PhoneStateListener.LISTEN_NONE) }
                legacyPhoneListener = null
            }
        } catch (_: Exception) {
        }
    }

    private fun processIncomingSms(address: String, body: String, timestamp: Long) {
        val contactName = PhoneHelper.resolveContactName(this, address) ?: ""
        val smsId = UUID.randomUUID().toString()
        val event = JSONObject().apply {
            put("id", smsId)
            put("type", "sms_received")
            put("address", address)
            put("contactName", contactName)
            put("body", body)
            put("timestamp", timestamp)
            put("isIncoming", true)
            put("status", "received")
        }
        dispatchToRemoteAndUi(event)
    }

    private fun handleCallStateChange(state: String, rawNumber: String) {
        val cleanNum = rawNumber.trim()

        if (state == "RINGING") {
            if (cleanNum.isNotEmpty()) {
                pendingBlankRingRunnable?.let { mainHandler.removeCallbacks(it) }
                pendingBlankRingRunnable = null

                if (lastCallState == "RINGING" && activeCallNumber == cleanNum && activeCallId != null) {
                    return
                }
                lastCallState = "RINGING"
                activeCallNumber = cleanNum
                if (activeCallId == null) {
                    activeCallId = UUID.randomUUID().toString()
                }
                val callId = activeCallId!!
                bgExecutor.submit {
                    val name = PhoneHelper.resolveContactName(this, cleanNum) ?: ""
                    activeCallName = name
                    val event = JSONObject().apply {
                        put("id", UUID.randomUUID().toString())
                        put("type", "call_ringing")
                        put("callId", callId)
                        put("number", cleanNum)
                        put("contactName", name)
                        put("timestamp", System.currentTimeMillis())
                    }
                    dispatchToRemoteAndUi(event)
                }
            } else {
                // Wait briefly in case PHONE_STATE delivers the number right after
                if (lastCallState == "RINGING" && activeCallId != null) return
                if (pendingBlankRingRunnable != null) return
                val r = Runnable {
                    pendingBlankRingRunnable = null
                    if (lastCallState != "RINGING") {
                        lastCallState = "RINGING"
                        val callId = UUID.randomUUID().toString()
                        activeCallId = callId
                        activeCallNumber = "ناشناس"
                        activeCallName = ""
                        bgExecutor.submit {
                            val event = JSONObject().apply {
                                put("id", UUID.randomUUID().toString())
                                put("type", "call_ringing")
                                put("callId", callId)
                                put("number", "ناشناس")
                                put("contactName", "")
                                put("timestamp", System.currentTimeMillis())
                            }
                            dispatchToRemoteAndUi(event)
                        }
                    }
                }
                pendingBlankRingRunnable = r
                mainHandler.postDelayed(r, 220)
            }
        } else if (state == "OFFHOOK") {
            pendingBlankRingRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingBlankRingRunnable = null
            if (lastCallState == "OFFHOOK") return
            val wasRinging = lastCallState == "RINGING"
            lastCallState = "OFFHOOK"
            val callId = activeCallId ?: UUID.randomUUID().toString()
            if (wasRinging) {
                val num = activeCallNumber
                val name = activeCallName
                bgExecutor.submit {
                    val event = JSONObject().apply {
                        put("id", UUID.randomUUID().toString())
                        put("type", "call_offhook")
                        put("callId", callId)
                        put("number", num)
                        put("contactName", name)
                        put("timestamp", System.currentTimeMillis())
                    }
                    dispatchToRemoteAndUi(event)
                }
            }
        } else if (state == "IDLE") {
            pendingBlankRingRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingBlankRingRunnable = null
            if (lastCallState == "IDLE") return
            lastCallState = "IDLE"
            val callId = activeCallId ?: ""
            val num = activeCallNumber
            val name = activeCallName
            activeCallId = null
            activeCallNumber = ""
            activeCallName = ""
            bgExecutor.submit {
                val event = JSONObject().apply {
                    put("id", UUID.randomUUID().toString())
                    put("type", "call_idle")
                    put("callId", callId)
                    put("number", num)
                    put("contactName", name)
                    put("timestamp", System.currentTimeMillis())
                }
                dispatchToRemoteAndUi(event)
            }
        }
    }

    fun dispatchToRemoteAndUi(eventJson: JSONObject) {
        val plain = eventJson.toString()
        val cfg = BridgePrefs.ensurePairingConfig(this)
        val bridgeId = cfg.getString("bridgeId")
        val key = cfg.getString("aesKeyB64")

        val encrypted = CryptoHelper.encryptEnvelope(plain, key)
        if (::lanServer.isInitialized) lanServer.broadcast(encrypted)
        if (::bleServer.isInitialized) bleServer.broadcast(encrypted)
        if (::mqttClient.isInitialized) {
            mqttClient.publish("phonebridge/v1/$bridgeId/to_ios", encrypted, qos = 1)
        }

        val sink = uiEventSink
        if (sink != null) {
            mainHandler.post { sink.invoke(plain) }
        } else {
            BridgePrefs.queueEvent(this, plain)
        }
    }

    private fun handleEncryptedInbound(rawEnvelope: String, via: String) {
        bgExecutor.submit {
            val key = BridgePrefs.getAesKey(this)
            val plain = CryptoHelper.decryptEnvelope(rawEnvelope, key) ?: return@submit
            val json = try {
                JSONObject(plain)
            } catch (_: Exception) {
                return@submit
            }

            val msgId = json.optString("id", "")
            if (msgId.isNotEmpty() && !seenInboundIds.add(msgId)) {
                return@submit // Deduplicate across LAN / BLE / MQTT
            }

            when (json.optString("type")) {
                "send_sms" -> {
                    val smsId = json.optString("messageId", msgId.ifEmpty { UUID.randomUUID().toString() })
                    val to = json.optString("to", "")
                    val body = json.optString("body", "")
                    val (ok, err) = PhoneHelper.sendSms(this, smsId, to, body)
                    if (!ok) {
                        val failEvent = JSONObject().apply {
                            put("id", UUID.randomUUID().toString())
                            put("type", "sms_status")
                            put("messageId", smsId)
                            put("status", "failed")
                            put("detail", err ?: "خطا در ارسال پیامک")
                            put("timestamp", System.currentTimeMillis())
                        }
                        dispatchToRemoteAndUi(failEvent)
                    } else {
                        val uiRecord = JSONObject().apply {
                            put("id", smsId)
                            put("type", "sms_outgoing")
                            put("address", to)
                            put("contactName", PhoneHelper.resolveContactName(this@BridgeForegroundService, to) ?: "")
                            put("body", body)
                            put("timestamp", System.currentTimeMillis())
                            put("isIncoming", false)
                            put("status", "sending")
                            put("via", via)
                        }
                        emitToUiOnly(uiRecord.toString())
                    }
                }

                "call_action" -> {
                    val action = json.optString("action", "")
                    val number = json.optString("number", "")
                    val smsBody = json.optString("smsBody", "")
                    val targetNumber = if (number.isNotBlank()) number else activeCallNumber

                    when (action) {
                        "reject" -> {
                            PhoneHelper.endCall(this)
                        }
                        "answer" -> {
                            PhoneHelper.acceptRingingCall(this)
                        }
                        "dial" -> {
                            PhoneHelper.dialNumber(this, number)
                        }
                        "auto_reply_sms" -> {
                            PhoneHelper.endCall(this)
                            if (targetNumber.isNotBlank() && targetNumber != "ناشناس" && smsBody.isNotBlank()) {
                                val smsId = UUID.randomUUID().toString()
                                PhoneHelper.sendSms(this, smsId, targetNumber, smsBody)
                            }
                        }
                        "ussd_forward_on" -> {
                            val forwardTo = number.ifBlank { BridgePrefs.getIphoneNumber(this) }
                            if (forwardTo.isBlank()) {
                                sendUssdResponse(false, "شماره آیفون در تنظیمات وارد نشده است", false)
                            } else {
                                BridgePrefs.updateConfig(this, null, null, null, null, null, null, forwardTo, null)
                                val code = "*21*$forwardTo#"
                                PhoneHelper.sendUssd(this, code) { ok, resp ->
                                    if (ok) BridgePrefs.setForwardingActive(this, true)
                                    sendUssdResponse(ok, resp, ok)
                                    emitStatusToUi()
                                }
                            }
                        }
                        "ussd_forward_off" -> {
                            PhoneHelper.sendUssd(this, "##21#") { ok, resp ->
                                if (ok) BridgePrefs.setForwardingActive(this, false)
                                sendUssdResponse(ok, resp, false)
                                emitStatusToUi()
                            }
                        }
                        "ussd_custom" -> {
                            if (number.isNotBlank()) {
                                PhoneHelper.sendUssd(this, number) { ok, resp ->
                                    sendUssdResponse(ok, resp, BridgePrefs.isForwardingActive(this))
                                }
                            }
                        }
                    }
                }

                "sync_request" -> {
                    val smsList = PhoneHelper.getRecentSms(this, 60)
                    val callList = PhoneHelper.getRecentCallLogs(this, 40)
                    val resp = JSONObject().apply {
                        put("id", UUID.randomUUID().toString())
                        put("type", "sync_response")
                        put("smsList", smsList)
                        put("callLogs", callList)
                        put("forwardingActive", BridgePrefs.isForwardingActive(this@BridgeForegroundService))
                        put("timestamp", System.currentTimeMillis())
                    }
                    dispatchToRemoteAndUi(resp)
                }

                "heartbeat" -> {
                    val ack = JSONObject().apply {
                        put("id", UUID.randomUUID().toString())
                        put("type", "heartbeat_ack")
                        put("via", via)
                        put("forwardingActive", BridgePrefs.isForwardingActive(this@BridgeForegroundService))
                        put("timestamp", System.currentTimeMillis())
                    }
                    dispatchToRemoteAndUi(ack)
                }
            }
        }
    }

    private fun sendUssdResponse(success: Boolean, message: String, forwardingActive: Boolean) {
        val resp = JSONObject().apply {
            put("id", UUID.randomUUID().toString())
            put("type", "ussd_result")
            put("success", success)
            put("message", message)
            put("forwardingActive", forwardingActive)
            put("timestamp", System.currentTimeMillis())
        }
        dispatchToRemoteAndUi(resp)
    }

    private fun emitToUiOnly(plainJson: String) {
        val sink = uiEventSink
        if (sink != null) {
            mainHandler.post { sink.invoke(plainJson) }
        } else {
            BridgePrefs.queueEvent(this, plainJson)
        }
    }
}
