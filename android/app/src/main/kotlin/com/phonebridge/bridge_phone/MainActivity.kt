package com.phonebridge.bridge_phone

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.UUID

class MainActivity : FlutterActivity() {
    companion object {
        private const val METHOD_CHANNEL = "com.phonebridge/android_bridge"
        private const val EVENT_CHANNEL = "com.phonebridge/android_events"
    }

    private var eventSink: EventChannel.EventSink? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    BridgeForegroundService.uiEventSink = { json ->
                        events?.success(json)
                    }
                    // Drain any missed events while UI was closed
                    val missed = BridgePrefs.drainQueuedEvents(applicationContext)
                    for (item in missed) {
                        events?.success(item)
                    }
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                    BridgeForegroundService.uiEventSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startService" -> {
                        BridgeForegroundService.startGateway(applicationContext)
                        result.success(true)
                    }
                    "stopService" -> {
                        BridgeForegroundService.stopGateway(applicationContext)
                        result.success(true)
                    }
                    "getServiceStatus" -> {
                        val svc = BridgeForegroundService.instance
                        if (svc != null) {
                            result.success(svc.getStatusSnapshot())
                        } else {
                            val cfg = BridgePrefs.ensurePairingConfig(applicationContext)
                            result.success(
                                mapOf(
                                    "running" to BridgeForegroundService.isRunning,
                                    "lanClients" to 0,
                                    "bleClients" to 0,
                                    "mqttConnected" to false,
                                    "lanPort" to cfg.optInt("lanPort", 8765),
                                    "ips" to PhoneHelper.getLocalIpAddresses(applicationContext),
                                    "forwardingActive" to BridgePrefs.isForwardingActive(applicationContext)
                                )
                            )
                        }
                    }
                    "getPairingConfig" -> {
                        val cfg = BridgePrefs.ensurePairingConfig(applicationContext)
                        cfg.put("ips", org.json.JSONArray(PhoneHelper.getLocalIpAddresses(applicationContext)))
                        result.success(cfg.toString())
                    }
                    "regeneratePairingConfig" -> {
                        val cfg = BridgePrefs.regeneratePairingConfig(applicationContext)
                        cfg.put("ips", org.json.JSONArray(PhoneHelper.getLocalIpAddresses(applicationContext)))
                        BridgeForegroundService.instance?.restartTransports()
                        result.success(cfg.toString())
                    }
                    "updateConfig" -> {
                        BridgePrefs.updateConfig(
                            context = applicationContext,
                            bridgeId = call.argument<String>("bridgeId"),
                            aesKeyB64 = call.argument<String>("aesKeyB64"),
                            lanPort = call.argument<Int>("lanPort"),
                            mqttHost = call.argument<String>("mqttHost"),
                            mqttPort = call.argument<Int>("mqttPort"),
                            mqttUseTls = call.argument<Boolean>("mqttUseTls"),
                            iphoneNumber = call.argument<String>("iphoneNumber"),
                            autoBoot = call.argument<Boolean>("autoBoot")
                        )
                        BridgeForegroundService.instance?.restartTransports()
                        result.success(true)
                    }
                    "getLocalIps" -> {
                        result.success(PhoneHelper.getLocalIpAddresses(applicationContext))
                    }
                    "getSystemSyncData" -> {
                        val smsList = PhoneHelper.getRecentSms(applicationContext, 60)
                        val callLogs = PhoneHelper.getRecentCallLogs(applicationContext, 40)
                        val obj = JSONObject().apply {
                            put("smsList", smsList)
                            put("callLogs", callLogs)
                            put("forwardingActive", BridgePrefs.isForwardingActive(applicationContext))
                        }
                        result.success(obj.toString())
                    }
                    "sendLocalSms" -> {
                        val id = call.argument<String>("messageId") ?: UUID.randomUUID().toString()
                        val to = call.argument<String>("to") ?: ""
                        val body = call.argument<String>("body") ?: ""
                        val (ok, err) = PhoneHelper.sendSms(applicationContext, id, to, body)
                        result.success(mapOf("ok" to ok, "error" to err))
                    }
                    "executeCallAction" -> {
                        val action = call.argument<String>("action") ?: ""
                        val number = call.argument<String>("number") ?: ""
                        when (action) {
                            "reject" -> {
                                val (ok, err) = PhoneHelper.endCall(applicationContext)
                                result.success(mapOf("ok" to ok, "message" to (err ?: "تماس رد شد")))
                            }
                            "answer" -> {
                                val (ok, err) = PhoneHelper.acceptRingingCall(applicationContext)
                                result.success(mapOf("ok" to ok, "message" to (err ?: "تماس پاسخ داده شد")))
                            }
                            "dial" -> {
                                val (ok, err) = PhoneHelper.dialNumber(applicationContext, number)
                                result.success(mapOf("ok" to ok, "message" to (err ?: "در حال شماره‌گیری")))
                            }
                            "ussd_forward_on" -> {
                                val target = number.ifBlank { BridgePrefs.getIphoneNumber(applicationContext) }
                                if (target.isBlank()) {
                                    result.success(mapOf("ok" to false, "message" to "شماره آیفون وارد نشده است"))
                                } else {
                                    PhoneHelper.sendUssd(applicationContext, "*21*$target#") { ok, resp ->
                                        if (ok) BridgePrefs.setForwardingActive(applicationContext, true)
                                        result.success(mapOf("ok" to ok, "message" to resp))
                                    }
                                }
                            }
                            "ussd_forward_off" -> {
                                PhoneHelper.sendUssd(applicationContext, "##21#") { ok, resp ->
                                    if (ok) BridgePrefs.setForwardingActive(applicationContext, false)
                                    result.success(mapOf("ok" to ok, "message" to resp))
                                }
                            }
                            else -> result.success(mapOf("ok" to false, "message" to "عملیات نامعتبر"))
                        }
                    }
                    "isBatteryOptimizationIgnored" -> {
                        val pm = getSystemService(POWER_SERVICE) as PowerManager
                        result.success(pm.isIgnoringBatteryOptimizations(packageName))
                    }
                    "requestIgnoreBatteryOptimization" -> {
                        try {
                            val pm = getSystemService(POWER_SERVICE) as PowerManager
                            if (!pm.isIgnoringBatteryOptimizations(packageName)) {
                                val i = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                                    data = Uri.parse("package:$packageName")
                                }
                                startActivity(i)
                            }
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        BridgeForegroundService.uiEventSink = null
        super.onDestroy()
    }
}
