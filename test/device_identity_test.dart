import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ydan_biad_sms_sender/main.dart';
import 'package:ydan_biad_sms_sender/services/device_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('generated uuid is a valid v4 uuid and unique', () {
    final a = DeviceIdentity.generateUuidV4();
    final b = DeviceIdentity.generateUuidV4();
    final pattern = RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
    expect(pattern.hasMatch(a), isTrue);
    expect(a, isNot(b));
  });

  test('device uuid persists across loads', () async {
    SharedPreferences.setMockInitialValues({});
    final first = await DeviceIdentity.loadOrCreate();
    final second = await DeviceIdentity.loadOrCreate();
    expect(second, first);
  });

  test('phone numbers are masked in the log', () {
    expect(maskPhoneForLog('781628009'), '781***009');
  });
}
