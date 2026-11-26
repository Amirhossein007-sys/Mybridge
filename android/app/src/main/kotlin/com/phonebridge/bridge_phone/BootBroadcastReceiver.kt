package com.phonebridge.bridge_phone

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class BootBroadcastReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action == Intent.ACTION_BOOT_COMPLETED || action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            if (BridgePrefs.isServiceEnabled(context) && BridgePrefs.isAutoBoot(context)) {
                BridgeForegroundService.startGateway(context)
            }
        }
    }
}
