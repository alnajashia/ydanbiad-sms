import 'dart:math';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent identity of this phone as one SMS sending device.
///
/// The UUID is generated once and kept in SharedPreferences, so it
/// survives app updates. Reinstalling the app creates a new device,
/// which the system admin can simply delete from the devices list.
/// The raw UUID is never shown in the interface.
class DeviceIdentity {
  static const _kDeviceUuid = 'sms_device_uuid';

  static final RegExp _uuidPattern = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

  /// Returns the stored device UUID, generating and saving one on
  /// first use.
  static Future<String> loadOrCreate() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_kDeviceUuid);
    if (saved != null && _uuidPattern.hasMatch(saved)) return saved;
    final created = generateUuidV4();
    await prefs.setString(_kDeviceUuid, created);
    return created;
  }

  /// Random RFC 4122 version 4 UUID.
  static String generateUuidV4([Random? random]) {
    final rng = random ?? Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10xx
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }
}
