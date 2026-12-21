package com.ydanbiad.sms_sender

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugins.GeneratedPluginRegistrant

/**
 * Permanent sending service.
 *
 * Once the user presses start, the enabled flag is persisted and
 * this service owns the whole poll/send loop in a headless Flutter
 * engine — no UI needs to stay alive. It restarts itself after
 * being killed (START_STICKY + task-removed alarm), after reboot
 * and after an app update (BootReceiver), and whenever the app is
 * opened. Only an explicit stop (logout) clears the flag.
 *
 * Battery: NO wake lock is held (the old version held a partial
 * wake lock forever). Between polls the CPU sleeps; the Dart loop
 * backs off to one poll a minute when idle. The foreground-service
 * type is specialUse, not dataSync, so Android 15's six-hour
 * dataSync cap and boot-start restriction do not stop it.
 */
class SmsGatewayService : Service() {

    private var engine: FlutterEngine? = null

    companion object {
        const val CHANNEL_ID = "ydan_sms_gateway_channel"
        const val NOTIFICATION_ID = 1091
        private const val PREFS = "sms_gateway_native"
        private const val KEY_ENABLED = "sending_enabled"

        fun isSendingEnabled(context: Context): Boolean =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getBoolean(KEY_ENABLED, false)

        fun setSendingEnabled(context: Context, enabled: Boolean) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_ENABLED, enabled)
                .apply()
        }

        fun start(context: Context) {
            val intent = Intent(context, SmsGatewayService::class.java)
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (e: Exception) {
                // Background-start restriction on some OEM builds:
                // the boot receiver, the task-removed alarm, or the
                // next app open will start it; never crash for this.
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!isSendingEnabled(this)) {
            stopSelf()
            return START_NOT_STICKY
        }

        val openIntent = Intent(this, MainActivity::class.java)
        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        val notification: Notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("يدبيد مرسل الرسائل")
            .setContentText("الإرسال مفعّل دائماً ويعمل في الخلفية")
            .setSmallIcon(android.R.drawable.ic_dialog_email)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentIntent(pendingIntent)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }

        ensureEngine()
        return START_STICKY
    }

    private fun ensureEngine() {
        if (engine != null) return
        val flutterEngine = FlutterEngine(this)
        GeneratedPluginRegistrant.registerWith(flutterEngine)
        NativeSmsHandler.register(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
            null,
        )
        val appBundlePath =
            FlutterInjector.instance().flutterLoader().findAppBundlePath()
        flutterEngine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(appBundlePath, "smsBackgroundMain"),
        )
        engine = flutterEngine
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Swiping the app away must not stop sending: ask the system
        // to restart the service shortly after.
        if (isSendingEnabled(this)) {
            val restart = Intent(this, SmsGatewayService::class.java)
            val pending = PendingIntent.getService(
                this,
                1,
                restart,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val alarm = getSystemService(Context.ALARM_SERVICE) as? AlarmManager
            alarm?.set(
                AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + 2_000,
                pending,
            )
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        engine?.destroy()
        engine = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "يدبيد مرسل الرسائل",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "إبقاء إرسال رسائل يد بيد مفعّلاً دائماً في الخلفية"
                setShowBadge(false)
            }
            val manager = getSystemService(NotificationManager::class.java)
            manager?.createNotificationChannel(channel)
        }
    }
}
