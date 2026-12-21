import 'dart:async';
import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import 'device_identity.dart';
import 'gateway_client.dart';
import 'native_sms.dart';
import 'sending_state.dart';

const _kDeviceToken = 'sms_device_token';

/// Headless entry point run by [SmsGatewayService] in its own Flutter
/// engine, independent of the UI. This is what makes «بدء الإرسال»
/// permanent: the loop lives in the foreground service, so leaving
/// the app, swiping it away, or rebooting (boot receiver restarts the
/// service) never stops sending and never needs the button again.
///
/// Battery: no wake lock is held. Between polls the CPU sleeps; an
/// empty queue backs off to one poll a minute and errors back off to
/// one retry every five minutes (see [nextPollDelay]).
@pragma('vm:entry-point')
Future<void> smsBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  await runSmsBackgroundLoop();
}

Future<void> _setStatus(SharedPreferences prefs, String status) async {
  await prefs.setString(kSendingStatus, status);
}

Future<void> runSmsBackgroundLoop() async {
  final prefs = await SharedPreferences.getInstance();
  const secureStorage = FlutterSecureStorage();
  final client = GatewayClient(
    baseUrl: AppConfig.baseUrl,
    gatewayKey: AppConfig.gatewayKey,
  );
  client.deviceUuid = await DeviceIdentity.loadOrCreate();
  var deviceName = 'هاتف أندرويد';
  var sims = const <SimCardInfo>[];
  var emptyStreak = 0;
  var errorStreak = 0;
  var pollsSinceRegister = 1 << 30; // register on the first pass

  Future<void> refreshDevice() async {
    final name = await NativeSmsBridge.getDeviceName();
    if (name.trim().isNotEmpty && name != 'Android Device') {
      deviceName = name.trim();
    }
    if (await NativeSmsBridge.hasPermissions()) {
      sims = await NativeSmsBridge.getSimCards();
    }
  }

  await refreshDevice();

  while (true) {
    await prefs.reload();
    if (prefs.getBool(kSendingEnabled) != true) {
      await _setStatus(prefs, 'stopped');
      break;
    }

    var delay = const Duration(seconds: 60);
    try {
      client.deviceToken = await secureStorage.read(key: _kDeviceToken) ?? '';
      if (client.deviceToken.isEmpty) {
        // Enabled forever, but nobody logged this device in yet:
        // wait quietly and pick up the login when it happens.
        await _setStatus(prefs, 'needs_login');
        delay = const Duration(minutes: 5);
      } else {
        if (pollsSinceRegister >= 20) {
          final registration = await client.registerDevice(
            deviceName: deviceName,
            sims: sims,
          );
          pollsSinceRegister = 0;
          final token = registration.deviceToken;
          if (token != null && token.isNotEmpty) {
            client.deviceToken = token;
            await secureStorage.write(key: _kDeviceToken, value: token);
          }
          if (!registration.isApproved) {
            await _setStatus(prefs, 'pending_approval');
            delay = const Duration(minutes: 5);
            await Future<void>.delayed(delay);
            continue;
          }
        }

        final result = await client.fetchPending(
          deviceName: deviceName,
          sims: sims,
        );
        pollsSinceRegister++;
        errorStreak = 0;
        await prefs.setInt(
          kLastPollAtMs,
          DateTime.now().millisecondsSinceEpoch,
        );
        await _setStatus(
          prefs,
          result.config.enabled ? 'running' : 'paused_by_admin',
        );

        final hadMessages = result.config.enabled && result.messages.isNotEmpty;
        emptyStreak = hadMessages ? 0 : emptyStreak + 1;

        if (hadMessages) {
          await prefs.reload();
          final localSim = prefs.getInt(kLocalSimSlot) ?? 1;
          final targetSlot = result.config.lockSimSelection
              ? (result.config.preferredSimSlot ?? 1)
              : localSim;
          for (var i = 0; i < result.messages.length; i++) {
            await prefs.reload();
            if (prefs.getBool(kSendingEnabled) != true) break;
            final msg = result.messages[i];
            int? usedSlot;
            try {
              usedSlot = await NativeSmsBridge.sendSms(
                phone: msg.recipientPhone,
                body: msg.body,
                simSlot: targetSlot,
              );
              await prefs.setInt(
                kSentCount,
                (prefs.getInt(kSentCount) ?? 0) + 1,
              );
            } catch (e) {
              await prefs.setInt(
                kFailedCount,
                (prefs.getInt(kFailedCount) ?? 0) + 1,
              );
              try {
                await client.reportResult(
                  messageId: msg.id,
                  sent: false,
                  deviceName: deviceName,
                  simSlot: targetSlot,
                  error: e.toString(),
                );
              } catch (_) {
                // The next poll re-checks state; a failed report must
                // not kill the permanent loop.
              }
              continue;
            }
            try {
              await client.reportResult(
                messageId: msg.id,
                sent: true,
                deviceName: deviceName,
                simSlot: usedSlot,
              );
            } catch (_) {
              // Sent but unconfirmed: keep going; the server-side
              // claim state decides what happens to that message.
            }
            if (i < result.messages.length - 1) {
              await Future<void>.delayed(
                Duration(milliseconds: result.config.sendDelayMs),
              );
            }
          }
        }

        delay = nextPollDelay(
          baseSeconds: result.config.pollIntervalSeconds,
          emptyStreak: emptyStreak,
          hadMessages: hadMessages,
          errorStreak: 0,
        );
      }
    } on GatewayRateLimitException catch (e) {
      await _setStatus(prefs, 'rate_limited');
      delay = Duration(seconds: e.retryAfterSeconds.clamp(1, 3600) + 1);
    } on GatewayBlockedException {
      // Admin blocked/deleted this device. The intent stays on: check
      // again in five minutes so unblocking resumes sending by itself
      // with no button press, without hammering the server meanwhile.
      await _setStatus(prefs, 'blocked_by_admin');
      pollsSinceRegister = 1 << 30;
      delay = const Duration(minutes: 5);
    } on GatewayAuthException catch (e) {
      await _setStatus(
        prefs,
        e.kind == GatewayAuthKind.pendingApproval
            ? 'pending_approval'
            : 'needs_login',
      );
      pollsSinceRegister = 1 << 30;
      delay = const Duration(minutes: 5);
    } catch (_) {
      errorStreak++;
      await _setStatus(prefs, 'retrying');
      delay = nextPollDelay(
        baseSeconds: 5,
        emptyStreak: emptyStreak,
        hadMessages: false,
        errorStreak: errorStreak,
      );
      if (errorStreak % 10 == 0) {
        try {
          await refreshDevice();
        } catch (_) {}
      }
    }

    await Future<void>.delayed(delay);
  }

  client.dispose();
}
