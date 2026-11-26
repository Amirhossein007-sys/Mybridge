package com.phonebridge.bridge_phone

import android.Manifest
import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.CallLog
import android.provider.ContactsContract
import android.provider.Telephony
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.net.Inet4Address
import java.net.NetworkInterface

object PhoneHelper {

    fun hasPermission(context: Context, permission: String): Boolean {
        return ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
    }

    fun resolveContactName(context: Context, phoneNumber: String?): String? {
        if (phoneNumber.isNullOrBlank()) return null
        if (!hasPermission(context, Manifest.permission.READ_CONTACTS)) return null
        return try {
            val uri = Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                Uri.encode(phoneNumber)
            )
            context.contentResolver.query(
                uri,
                arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    cursor.getString(0)
                } else {
                    null
                }
            }
        } catch (_: Exception) {
            null
        }
    }

    fun getRecentSms(context: Context, limit: Int = 60): JSONArray {
        val result = JSONArray()
        if (!hasPermission(context, Manifest.permission.READ_SMS)) return result
        val nameCache = HashMap<String, String?>()

        try {
            val projection = arrayOf(
                Telephony.Sms._ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.BODY,
                Telephony.Sms.DATE,
                Telephony.Sms.TYPE
            )
            context.contentResolver.query(
                Telephony.Sms.CONTENT_URI,
                projection,
                null,
                null,
                "${Telephony.Sms.DATE} DESC"
            )?.use { cursor ->
                var count = 0
                while (cursor.moveToNext() && count < limit) {
                    val id = cursor.getString(0) ?: ""
                    val address = cursor.getString(1) ?: ""
                    val body = cursor.getString(2) ?: ""
                    val date = cursor.getLong(3)
                    val type = cursor.getInt(4) // 1=inbox, 2=sent

                    if (address.isBlank() && body.isBlank()) continue

                    val contactName = nameCache.getOrPut(address) {
                        resolveContactName(context, address)
                    }

                    val obj = JSONObject().apply {
                        put("id", "sys_sms_$id")
                        put("address", address)
                        put("contactName", contactName ?: "")
                        put("body", body)
                        put("timestamp", date)
                        put("isIncoming", type == Telephony.Sms.MESSAGE_TYPE_INBOX)
                        put("status", if (type == Telephony.Sms.MESSAGE_TYPE_INBOX) "received" else "sent")
                    }
                    result.put(obj)
                    count++
                }
            }
        } catch (_: Exception) {
        }
        return result
    }

    fun getRecentCallLogs(context: Context, limit: Int = 40): JSONArray {
        val result = JSONArray()
        if (!hasPermission(context, Manifest.permission.READ_CALL_LOG)) return result
        val nameCache = HashMap<String, String?>()

        try {
            val projection = arrayOf(
                CallLog.Calls._ID,
                CallLog.Calls.NUMBER,
                CallLog.Calls.CACHED_NAME,
                CallLog.Calls.DATE,
                CallLog.Calls.DURATION,
                CallLog.Calls.TYPE
            )
            context.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                projection,
                null,
                null,
                "${CallLog.Calls.DATE} DESC"
            )?.use { cursor ->
                var count = 0
                while (cursor.moveToNext() && count < limit) {
                    val id = cursor.getString(0) ?: ""
                    val number = cursor.getString(1) ?: ""
                    val cachedName = cursor.getString(2)
                    val date = cursor.getLong(3)
                    val duration = cursor.getLong(4)
                    val type = cursor.getInt(5)

                    val resolvedName = if (!cachedName.isNullOrBlank()) {
                        cachedName
                    } else {
                        nameCache.getOrPut(number) { resolveContactName(context, number) }
                    }

                    val typeName = when (type) {
                        CallLog.Calls.INCOMING_TYPE -> "incoming"
                        CallLog.Calls.OUTGOING_TYPE -> "outgoing"
                        CallLog.Calls.MISSED_TYPE -> "missed"
                        CallLog.Calls.REJECTED_TYPE -> "rejected"
                        else -> "other"
                    }

                    val obj = JSONObject().apply {
                        put("id", "sys_call_$id")
                        put("number", number)
                        put("contactName", resolvedName ?: "")
                        put("timestamp", date)
                        put("durationSec", duration)
                        put("callType", typeName)
                    }
                    result.put(obj)
                    count++
                }
            }
        } catch (_: Exception) {
        }
        return result
    }

    @Suppress("DEPRECATION")
    fun sendSms(context: Context, messageId: String, phoneNumber: String, body: String): Pair<Boolean, String?> {
        if (!hasPermission(context, Manifest.permission.SEND_SMS)) {
            return Pair(false, "SEND_SMS permission not granted")
        }
        if (phoneNumber.isBlank() || body.isBlank()) {
            return Pair(false, "Invalid phone number or empty message")
        }
        return try {
            val smsManager: SmsManager = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                context.getSystemService(SmsManager::class.java)
            } else {
                SmsManager.getDefault()
            }

            val parts = smsManager.divideMessage(body)
            val sentIntents = ArrayList<PendingIntent>(parts.size)
            val deliveredIntents = ArrayList<PendingIntent>(parts.size)

            for (i in 0 until parts.size) {
                val sentIntent = Intent(context, SmsDeliveryReceiver::class.java).apply {
                    action = SmsDeliveryReceiver.ACTION_SMS_SENT
                    putExtra("messageId", messageId)
                    putExtra("partIndex", i)
                    putExtra("totalParts", parts.size)
                }
                val deliveredIntent = Intent(context, SmsDeliveryReceiver::class.java).apply {
                    action = SmsDeliveryReceiver.ACTION_SMS_DELIVERED
                    putExtra("messageId", messageId)
                    putExtra("partIndex", i)
                    putExtra("totalParts", parts.size)
                }
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                val reqCodeBase = (messageId.hashCode() and 0x00FFFFFF) + (i * 2)
                sentIntents.add(PendingIntent.getBroadcast(context, reqCodeBase, sentIntent, flags))
                deliveredIntents.add(PendingIntent.getBroadcast(context, reqCodeBase + 1, deliveredIntent, flags))
            }

            if (parts.size == 1) {
                smsManager.sendTextMessage(phoneNumber, null, body, sentIntents[0], deliveredIntents[0])
            } else {
                smsManager.sendMultipartTextMessage(phoneNumber, null, parts, sentIntents, deliveredIntents)
            }
            Pair(true, null)
        } catch (e: Exception) {
            Pair(false, e.message ?: "Failed to send SMS")
        }
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    fun endCall(context: Context): Pair<Boolean, String?> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            return Pair(false, "Requires Android 9+ to reject calls programmatically")
        }
        if (!hasPermission(context, Manifest.permission.ANSWER_PHONE_CALLS)) {
            return Pair(false, "ANSWER_PHONE_CALLS permission not granted")
        }
        return try {
            val tm = context.getSystemService(Context.TELECOM_SERVICE) as TelecomManager
            val ok = tm.endCall()
            Pair(ok, if (ok) null else "No active call or blocked by system")
        } catch (e: Exception) {
            Pair(false, e.message)
        }
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    fun acceptRingingCall(context: Context): Pair<Boolean, String?> {
        if (!hasPermission(context, Manifest.permission.ANSWER_PHONE_CALLS)) {
            return Pair(false, "ANSWER_PHONE_CALLS permission not granted")
        }
        return try {
            val tm = context.getSystemService(Context.TELECOM_SERVICE) as TelecomManager
            tm.acceptRingingCall()
            Pair(true, null)
        } catch (e: Exception) {
            Pair(false, e.message)
        }
    }

    @SuppressLint("MissingPermission")
    fun dialNumber(context: Context, number: String): Pair<Boolean, String?> {
        if (number.isBlank()) return Pair(false, "Empty phone number")
        if (!hasPermission(context, Manifest.permission.CALL_PHONE)) {
            return Pair(false, "CALL_PHONE permission not granted")
        }
        return try {
            val uri = Uri.parse("tel:${Uri.encode(number)}")
            val intent = Intent(Intent.ACTION_CALL, uri).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
            Pair(true, null)
        } catch (e: Exception) {
            Pair(false, e.message)
        }
    }

    @SuppressLint("MissingPermission")
    fun sendUssd(context: Context, ussdCode: String, onResult: (Boolean, String) -> Unit) {
        if (!hasPermission(context, Manifest.permission.CALL_PHONE)) {
            onResult(false, "مجوز CALL_PHONE داده نشده است")
            return
        }
        try {
            val tm = context.getSystemService(Context.TELEPHONY_SERVICE) as TelephonyManager
            val handler = Handler(Looper.getMainLooper())
            tm.sendUssdRequest(
                ussdCode,
                object : TelephonyManager.UssdResponseCallback() {
                    override fun onReceiveUssdResponse(
                        telephonyManager: TelephonyManager?,
                        request: String?,
                        response: CharSequence?
                    ) {
                        onResult(true, response?.toString() ?: "انجام شد")
                    }

                    override fun onReceiveUssdResponseFailed(
                        telephonyManager: TelephonyManager?,
                        request: String?,
                        failureCode: Int
                    ) {
                        // Fallback to standard ACTION_CALL dialer for USSD on OEMs that restrict API USSD
                        val fallbackOk = dialNumber(context, ussdCode).first
                        if (fallbackOk) {
                            onResult(true, "کد USSD از طریق شماره‌گیر سیستم ارسال شد (کد: $failureCode)")
                        } else {
                            onResult(false, "خطا در اجرای کد دستوری (کد: $failureCode)")
                        }
                    }
                },
                handler
            )
        } catch (e: Exception) {
            val fallbackOk = dialNumber(context, ussdCode).first
            if (fallbackOk) {
                onResult(true, "کد USSD از طریق شماره‌گیر ارسال شد")
            } else {
                onResult(false, e.message ?: "خطا در اجرای USSD")
            }
        }
    }

    fun getLocalIpAddresses(context: Context): List<String> {
        val ips = mutableListOf<String>()
        try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val network = cm.activeNetwork
            val props: LinkProperties? = cm.getLinkProperties(network)
            props?.linkAddresses?.forEach { la ->
                val addr = la.address
                if (addr is Inet4Address && !addr.isLoopbackAddress) {
                    addr.hostAddress?.let { ips.add(it) }
                }
            }
        } catch (_: Exception) {
        }
        if (ips.isEmpty()) {
            try {
                val ifaces = NetworkInterface.getNetworkInterfaces()
                while (ifaces.hasMoreElements()) {
                    val iface = ifaces.nextElement()
                    if (!iface.isUp || iface.isLoopback) continue
                    val addrs = iface.inetAddresses
                    while (addrs.hasMoreElements()) {
                        val addr = addrs.nextElement()
                        if (addr is Inet4Address && !addr.isLoopbackAddress) {
                            addr.hostAddress?.let {
                                if (!ips.contains(it)) ips.add(it)
                            }
                        }
                    }
                }
            } catch (_: Exception) {
            }
        }
        return ips
    }
}
