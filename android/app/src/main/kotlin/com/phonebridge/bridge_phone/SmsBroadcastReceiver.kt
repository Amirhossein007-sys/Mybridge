package com.phonebridge.bridge_phone

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Telephony

class SmsBroadcastReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        if (!BridgePrefs.isServiceEnabled(context)) return

        val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent)
        if (messages.isNullOrEmpty()) return

        // Group multipart PDUs by originating address
        val grouped = LinkedHashMap<String, StringBuilder>()
        var latestTimestamp = System.currentTimeMillis()
        for (sms in messages) {
            val addr = sms.displayOriginatingAddress ?: sms.originatingAddress ?: ""
            val body = sms.displayMessageBody ?: sms.messageBody ?: ""
            latestTimestamp = sms.timestampMillis.takeIf { it > 0 } ?: latestTimestamp
            grouped.getOrPut(addr) { StringBuilder() }.append(body)
        }

        for ((address, bodyBuilder) in grouped) {
            val serviceIntent = Intent(context, BridgeForegroundService::class.java).apply {
                action = BridgeForegroundService.ACTION_SMS_INCOMING
                putExtra("address", address)
                putExtra("body", bodyBuilder.toString())
                putExtra("timestamp", latestTimestamp)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        }
    }
}
