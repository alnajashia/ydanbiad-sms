package com.ydanbiad.sms_sender

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        NativeSmsHandler.register(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
            this,
        )
        // If sending was enabled once, it stays enabled forever:
        // make sure the background service is alive whenever the app
        // is opened, with no need to press start again.
        if (SmsGatewayService.isSendingEnabled(this)) {
            SmsGatewayService.start(this)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        NativeSmsHandler.onRequestPermissionsResult(requestCode, grantResults)
    }
}
