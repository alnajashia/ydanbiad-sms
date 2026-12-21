package com.ydanbiad.sms_sender

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.telephony.SmsManager
import android.telephony.SubscriptionInfo
import android.telephony.SubscriptionManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The native SMS bridge, registered on BOTH the UI engine (via
 * [MainActivity]) and the headless background engine (via
 * [SmsGatewayService]) so sending keeps working with no UI alive.
 * Activity-only actions (permission prompts, battery settings) are
 * only available when [activity] is present.
 */
object NativeSmsHandler {

    const val CHANNEL_NAME = "com.ydanbiad.sms_sender/native"
    private const val PERMISSION_REQ_CODE = 4041
    private var pendingPermResult: MethodChannel.Result? = null

    fun register(context: Context, messenger: BinaryMessenger, activity: Activity?) {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler { call, result ->
            when (call.method) {
                "hasPermissions" -> result.success(hasAllPermissions(context))
                "requestPermissions" -> {
                    if (hasAllPermissions(context)) {
                        result.success(true)
                    } else if (activity == null) {
                        result.success(false)
                    } else {
                        pendingPermResult = result
                        ActivityCompat.requestPermissions(
                            activity,
                            requiredPermissions(),
                            PERMISSION_REQ_CODE,
                        )
                    }
                }
                "getDeviceName" ->
                    result.success("${Build.MANUFACTURER} ${Build.MODEL}".trim())
                "getSimCards" -> result.success(getInstalledSims(context))
                "sendSms" -> {
                    val phone = call.argument<String>("phone") ?: ""
                    val body = call.argument<String>("body") ?: ""
                    val simSlot = call.argument<Int>("simSlot")
                    try {
                        val usedSlot = sendSmsViaSim(context, phone, body, simSlot)
                        result.success(mapOf("ok" to true, "sim_slot" to usedSlot))
                    } catch (e: Exception) {
                        result.error("SMS_FAILED", e.message ?: "Failed to send SMS", null)
                    }
                }
                "startForegroundService" -> {
                    SmsGatewayService.setSendingEnabled(context, true)
                    SmsGatewayService.start(context)
                    result.success(true)
                }
                "stopForegroundService" -> {
                    SmsGatewayService.setSendingEnabled(context, false)
                    context.stopService(Intent(context, SmsGatewayService::class.java))
                    result.success(true)
                }
                "isSendingEnabled" ->
                    result.success(SmsGatewayService.isSendingEnabled(context))
                "isIgnoringBatteryOptimizations" -> {
                    val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                    result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                            pm.isIgnoringBatteryOptimizations(context.packageName),
                    )
                }
                "requestIgnoreBatteryOptimizations" -> {
                    if (activity != null) requestBatteryExemption(activity)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        grantResults: IntArray,
    ) {
        if (requestCode == PERMISSION_REQ_CODE) {
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            pendingPermResult?.success(granted)
            pendingPermResult = null
        }
    }

    private fun requiredPermissions(): Array<String> {
        val perms = mutableListOf(
            Manifest.permission.SEND_SMS,
            Manifest.permission.READ_PHONE_STATE,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        return perms.toTypedArray()
    }

    private fun hasAllPermissions(context: Context): Boolean {
        return requiredPermissions().all {
            ContextCompat.checkSelfPermission(context, it) ==
                PackageManager.PERMISSION_GRANTED
        }
    }

    @SuppressLint("MissingPermission")
    private fun getActiveSubscriptions(context: Context): List<SubscriptionInfo> {
        if (ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.READ_PHONE_STATE,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            return emptyList()
        }
        val subMgr = context.getSystemService(
            Context.TELEPHONY_SUBSCRIPTION_SERVICE,
        ) as? SubscriptionManager ?: return emptyList()
        return subMgr.activeSubscriptionInfoList ?: emptyList()
    }

    private fun getInstalledSims(context: Context): List<Map<String, Any>> {
        return getActiveSubscriptions(context)
            .sortedBy { it.simSlotIndex }
            .map { info ->
                mapOf(
                    "slot" to (info.simSlotIndex + 1),
                    "subscription_id" to info.subscriptionId,
                    "carrier" to (info.carrierName?.toString() ?: ""),
                    "display_name" to
                        (info.displayName?.toString() ?: "SIM ${info.simSlotIndex + 1}"),
                )
            }
    }

    private fun sendSmsViaSim(
        context: Context,
        phone: String,
        body: String,
        simSlot: Int?,
    ): Int? {
        if (phone.isBlank() || body.isBlank()) {
            throw IllegalArgumentException("Phone and message body are required.")
        }
        if (ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.SEND_SMS,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            throw SecurityException("SEND_SMS permission is not granted.")
        }

        val subs = getActiveSubscriptions(context)
        val targetSub = if (simSlot != null) {
            subs.firstOrNull { it.simSlotIndex == (simSlot - 1) }
        } else {
            null
        }

        val smsManager: SmsManager = if (targetSub != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                context.getSystemService(SmsManager::class.java)
                    .createForSubscriptionId(targetSub.subscriptionId)
            } else {
                @Suppress("DEPRECATION")
                SmsManager.getSmsManagerForSubscriptionId(targetSub.subscriptionId)
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                context.getSystemService(SmsManager::class.java)
            } else {
                @Suppress("DEPRECATION")
                SmsManager.getDefault()
            }
        }

        val parts = smsManager.divideMessage(body)
        if (parts.size > 1) {
            smsManager.sendMultipartTextMessage(phone, null, parts, null, null)
        } else {
            smsManager.sendTextMessage(phone, null, body, null, null)
        }

        return targetSub?.let { it.simSlotIndex + 1 } ?: simSlot
    }

    @SuppressLint("BatteryLife")
    private fun requestBatteryExemption(activity: Activity) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
            if (!pm.isIgnoringBatteryOptimizations(activity.packageName)) {
                val intent = Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                ).apply {
                    data = Uri.parse("package:${activity.packageName}")
                }
                activity.startActivity(intent)
            }
        }
    }
}
