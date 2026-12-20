package com.ydanbiad.sms_sender

import android.Manifest
import android.annotation.SuppressLint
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
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private val channelName = "com.ydanbiad.sms_sender/native"
    private val permissionReqCode = 4041
    private var pendingPermResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasPermissions" -> result.success(hasAllPermissions())
                    "requestPermissions" -> {
                        if (hasAllPermissions()) {
                            result.success(true)
                        } else {
                            pendingPermResult = result
                            ActivityCompat.requestPermissions(this, requiredPermissions(), permissionReqCode)
                        }
                    }
                    "getDeviceName" -> result.success("${Build.MANUFACTURER} ${Build.MODEL}".trim())
                    "getSimCards" -> result.success(getInstalledSims())
                    "sendSms" -> {
                        val phone = call.argument<String>("phone") ?: ""
                        val body = call.argument<String>("body") ?: ""
                        val simSlot = call.argument<Int>("simSlot") // 1 or 2 or null
                        try {
                            val usedSlot = sendSmsViaSim(phone, body, simSlot)
                            result.success(mapOf("ok" to true, "sim_slot" to usedSlot))
                        } catch (e: Exception) {
                            result.error("SMS_FAILED", e.message ?: "Failed to send SMS", null)
                        }
                    }
                    "startForegroundService" -> {
                        val svcIntent = Intent(this, SmsGatewayService::class.java)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(svcIntent)
                        } else {
                            startService(svcIntent)
                        }
                        result.success(true)
                    }
                    "stopForegroundService" -> {
                        stopService(Intent(this, SmsGatewayService::class.java))
                        result.success(true)
                    }
                    "isIgnoringBatteryOptimizations" -> {
                        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                        result.success(Build.VERSION.SDK_INT < Build.VERSION_CODES.M || pm.isIgnoringBatteryOptimizations(packageName))
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        requestBatteryExemption()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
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

    private fun hasAllPermissions(): Boolean {
        return requiredPermissions().all {
            ContextCompat.checkSelfPermission(this, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == permissionReqCode) {
            val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            pendingPermResult?.success(granted)
            pendingPermResult = null
        }
    }

    @SuppressLint("MissingPermission")
    private fun getActiveSubscriptions(): List<SubscriptionInfo> {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) {
            return emptyList()
        }
        val subMgr = getSystemService(Context.TELEPHONY_SUBSCRIPTION_SERVICE) as? SubscriptionManager
            ?: return emptyList()
        return subMgr.activeSubscriptionInfoList ?: emptyList()
    }

    private fun getInstalledSims(): List<Map<String, Any>> {
        return getActiveSubscriptions()
            .sortedBy { it.simSlotIndex }
            .map { info ->
                mapOf(
                    "slot" to (info.simSlotIndex + 1), // 1-based: SIM 1 / SIM 2
                    "subscription_id" to info.subscriptionId,
                    "carrier" to (info.carrierName?.toString() ?: ""),
                    "display_name" to (info.displayName?.toString() ?: "SIM ${info.simSlotIndex + 1}"),
                )
            }
    }

    private fun sendSmsViaSim(phone: String, body: String, simSlot: Int?): Int? {
        if (phone.isBlank() || body.isBlank()) {
            throw IllegalArgumentException("Phone and message body are required.")
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.SEND_SMS) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("SEND_SMS permission is not granted.")
        }

        val subs = getActiveSubscriptions()
        val targetSub = if (simSlot != null) {
            subs.firstOrNull { it.simSlotIndex == (simSlot - 1) }
        } else {
            null
        }

        val smsManager: SmsManager = if (targetSub != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                applicationContext.getSystemService(SmsManager::class.java)
                    .createForSubscriptionId(targetSub.subscriptionId)
            } else {
                @Suppress("DEPRECATION")
                SmsManager.getSmsManagerForSubscriptionId(targetSub.subscriptionId)
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                applicationContext.getSystemService(SmsManager::class.java)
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
    private fun requestBatteryExemption() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            if (!pm.isIgnoringBatteryOptimizations(packageName)) {
                val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = Uri.parse("package:$packageName")
                }
                startActivity(intent)
            }
        }
    }
}
