package com.phonebridge.bridge_phone

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.telephony.SmsManager

class SmsDeliveryReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_SMS_SENT = "com.phonebridge.SMS_SENT"
        const val ACTION_SMS_DELIVERED = "com.phonebridge.SMS_DELIVERED"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val messageId = intent.getStringExtra("messageId") ?: return
        val partIndex = intent.getIntExtra("partIndex", 0)
        val totalParts = intent.getIntExtra("totalParts", 1)

        // Report final part or immediate failure
        val isSuccess = resultCode == Activity.RESULT_OK
        if (isSuccess && partIndex < totalParts - 1) return

        val (status, detail) = when (intent.action) {
            ACTION_SMS_SENT -> {
                if (isSuccess) {
                    "sent" to "ارسال شد"
                } else {
                    val reason = when (resultCode) {
                        SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "خطای عمومی اپراتور"
                        SmsManager.RESULT_ERROR_NO_SERVICE -> "عدم آنتن‌دهی سیم‌کارت"
                        SmsManager.RESULT_ERROR_RADIO_OFF -> "حالت پرواز فعال است"
                        else -> "ارسال ناموفق (کد $resultCode)"
                    }
                    "failed" to reason
                }
            }
            ACTION_SMS_DELIVERED -> {
                if (isSuccess) "delivered" to "تحویل داده شد" else "sent" to "تحویل تایید نشد"
            }
            else -> return
        }

        if (!BridgePrefs.isServiceEnabled(context)) return
        val serviceIntent = Intent(context, BridgeForegroundService::class.java).apply {
            action = BridgeForegroundService.ACTION_SMS_STATUS
            putExtra("messageId", messageId)
            putExtra("status", status)
            putExtra("detail", detail)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            context.startForegroundService(serviceIntent)
        } else {
            context.startService(serviceIntent)
        }
    }
}
