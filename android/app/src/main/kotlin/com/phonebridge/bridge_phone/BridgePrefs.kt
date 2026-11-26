package com.phonebridge.bridge_phone

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

object BridgePrefs {
    private const val PREF_NAME = "phone_bridge_native_prefs"
    private const val KEY_BRIDGE_ID = "bridge_id"
    private const val KEY_AES_KEY = "aes_key"
    private const val KEY_LAN_PORT = "lan_port"
    private const val KEY_MQTT_HOST = "mqtt_host"
    private const val KEY_MQTT_PORT = "mqtt_port"
    private const val KEY_MQTT_TLS = "mqtt_tls"
    private const val KEY_SERVICE_ENABLED = "service_enabled"
    private const val KEY_AUTO_BOOT = "auto_boot"
    private const val KEY_IPHONE_NUMBER = "iphone_number"
    private const val KEY_FORWARDING_ACTIVE = "forwarding_active"
    private const val KEY_PENDING_EVENTS = "pending_events"

    private fun prefs(context: Context): SharedPreferences {
        return context.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
    }

    @Synchronized
    fun ensurePairingConfig(context: Context): JSONObject {
        val p = prefs(context)
        var bridgeId = p.getString(KEY_BRIDGE_ID, null)
        var aesKey = p.getString(KEY_AES_KEY, null)
        if (bridgeId.isNullOrBlank()) {
            bridgeId = CryptoHelper.generateBridgeId()
            p.edit().putString(KEY_BRIDGE_ID, bridgeId).apply()
        }
        if (aesKey.isNullOrBlank()) {
            aesKey = CryptoHelper.generateKeyBase64()
            p.edit().putString(KEY_AES_KEY, aesKey).apply()
        }
        return JSONObject().apply {
            put("bridgeId", bridgeId)
            put("aesKeyB64", aesKey)
            put("lanPort", getLanPort(context))
            put("mqttHost", getMqttHost(context))
            put("mqttPort", getMqttPort(context))
            put("mqttUseTls", getMqttUseTls(context))
            put("iphoneNumber", getIphoneNumber(context))
        }
    }

    @Synchronized
    fun regeneratePairingConfig(context: Context): JSONObject {
        val bridgeId = CryptoHelper.generateBridgeId()
        val aesKey = CryptoHelper.generateKeyBase64()
        prefs(context).edit()
            .putString(KEY_BRIDGE_ID, bridgeId)
            .putString(KEY_AES_KEY, aesKey)
            .apply()
        return ensurePairingConfig(context)
    }

    fun updateConfig(
        context: Context,
        bridgeId: String?,
        aesKeyB64: String?,
        lanPort: Int?,
        mqttHost: String?,
        mqttPort: Int?,
        mqttUseTls: Boolean?,
        iphoneNumber: String?,
        autoBoot: Boolean?
    ) {
        val ed = prefs(context).edit()
        if (!bridgeId.isNullOrBlank()) ed.putString(KEY_BRIDGE_ID, bridgeId)
        if (!aesKeyB64.isNullOrBlank()) ed.putString(KEY_AES_KEY, aesKeyB64)
        if (lanPort != null && lanPort in 1024..65535) ed.putInt(KEY_LAN_PORT, lanPort)
        if (!mqttHost.isNullOrBlank()) ed.putString(KEY_MQTT_HOST, mqttHost.trim())
        if (mqttPort != null && mqttPort in 1..65535) ed.putInt(KEY_MQTT_PORT, mqttPort)
        if (mqttUseTls != null) ed.putBoolean(KEY_MQTT_TLS, mqttUseTls)
        if (iphoneNumber != null) ed.putString(KEY_IPHONE_NUMBER, iphoneNumber.trim())
        if (autoBoot != null) ed.putBoolean(KEY_AUTO_BOOT, autoBoot)
        ed.apply()
    }

    fun getBridgeId(context: Context): String =
        ensurePairingConfig(context).getString("bridgeId")

    fun getAesKey(context: Context): String =
        ensurePairingConfig(context).getString("aesKeyB64")

    fun getLanPort(context: Context): Int =
        prefs(context).getInt(KEY_LAN_PORT, 8765)

    fun getMqttHost(context: Context): String =
        prefs(context).getString(KEY_MQTT_HOST, "broker.emqx.io") ?: "broker.emqx.io"

    fun getMqttPort(context: Context): Int =
        prefs(context).getInt(KEY_MQTT_PORT, 8883)

    fun getMqttUseTls(context: Context): Boolean =
        prefs(context).getBoolean(KEY_MQTT_TLS, true)

    fun getIphoneNumber(context: Context): String =
        prefs(context).getString(KEY_IPHONE_NUMBER, "") ?: ""

    fun isServiceEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_SERVICE_ENABLED, false)

    fun setServiceEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_SERVICE_ENABLED, enabled).apply()
    }

    fun isAutoBoot(context: Context): Boolean =
        prefs(context).getBoolean(KEY_AUTO_BOOT, true)

    fun isForwardingActive(context: Context): Boolean =
        prefs(context).getBoolean(KEY_FORWARDING_ACTIVE, false)

    fun setForwardingActive(context: Context, active: Boolean) {
        prefs(context).edit().putBoolean(KEY_FORWARDING_ACTIVE, active).apply()
    }

    @Synchronized
    fun queueEvent(context: Context, jsonEvent: String) {
        val p = prefs(context)
        val raw = p.getString(KEY_PENDING_EVENTS, "[]") ?: "[]"
        val arr = try {
            JSONArray(raw)
        } catch (_: Exception) {
            JSONArray()
        }
        arr.put(jsonEvent)
        val trimmed = if (arr.length() > 150) {
            val next = JSONArray()
            for (i in (arr.length() - 150) until arr.length()) {
                next.put(arr.get(i))
            }
            next
        } else {
            arr
        }
        p.edit().putString(KEY_PENDING_EVENTS, trimmed.toString()).apply()
    }

    @Synchronized
    fun drainQueuedEvents(context: Context): List<String> {
        val p = prefs(context)
        val raw = p.getString(KEY_PENDING_EVENTS, "[]") ?: "[]"
        p.edit().putString(KEY_PENDING_EVENTS, "[]").apply()
        val list = mutableListOf<String>()
        try {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                list.add(arr.getString(i))
            }
        } catch (_: Exception) {
        }
        return list
    }
}
