package com.ydanbiad.sms_sender

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Restarts permanent sending after reboot or an app update, with no
 * need to open the app or press start again — but only if the user
 * had enabled sending before.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        when (intent?.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            -> {
                if (SmsGatewayService.isSendingEnabled(context)) {
                    SmsGatewayService.start(context)
                }
            }
        }
    }
}
