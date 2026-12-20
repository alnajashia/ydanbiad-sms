import 'package:flutter/services.dart';

class SimCardInfo {
  final int slot; // 1 or 2
  final int subscriptionId;
  final String carrier;
  final String displayName;

  const SimCardInfo({
    required this.slot,
    required this.subscriptionId,
    required this.carrier,
    required this.displayName,
  });

  factory SimCardInfo.fromMap(Map<dynamic, dynamic> map) {
    return SimCardInfo(
      slot: (map['slot'] as num?)?.toInt() ?? 1,
      subscriptionId: (map['subscription_id'] as num?)?.toInt() ?? 0,
      carrier: (map['carrier'] ?? '').toString(),
      displayName: (map['display_name'] ?? 'SIM').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'slot': slot,
        'carrier': carrier,
        'display_name': displayName,
      };
}

class NativeSmsBridge {
  static const MethodChannel _channel =
      MethodChannel('com.ydanbiad.sms_sender/native');

  static Future<bool> hasPermissions() async {
    return (await _channel.invokeMethod<bool>('hasPermissions')) ?? false;
  }

  static Future<bool> requestPermissions() async {
    return (await _channel.invokeMethod<bool>('requestPermissions')) ?? false;
  }

  static Future<String> getDeviceName() async {
    return (await _channel.invokeMethod<String>('getDeviceName')) ??
        'Android Device';
  }

  static Future<List<SimCardInfo>> getSimCards() async {
    final raw = await _channel.invokeMethod<List<dynamic>>('getSimCards');
    if (raw == null) return const [];
    return raw
        .whereType<Map<dynamic, dynamic>>()
        .map(SimCardInfo.fromMap)
        .toList();
  }

  static Future<int?> sendSms({
    required String phone,
    required String body,
    int? simSlot,
  }) async {
    final res = await _channel.invokeMethod<Map<dynamic, dynamic>>('sendSms', {
      'phone': phone,
      'body': body,
      'simSlot': simSlot,
    });
    return (res?['sim_slot'] as num?)?.toInt() ?? simSlot;
  }

  static Future<void> startForegroundService() async {
    await _channel.invokeMethod('startForegroundService');
  }

  static Future<void> stopForegroundService() async {
    await _channel.invokeMethod('stopForegroundService');
  }

  static Future<bool> isIgnoringBatteryOptimizations() async {
    return await _channel
            .invokeMethod<bool>('isIgnoringBatteryOptimizations') ??
        false;
  }

  static Future<void> requestIgnoreBatteryOptimizations() async {
    await _channel.invokeMethod('requestIgnoreBatteryOptimizations');
  }
}
