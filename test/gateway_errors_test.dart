import 'package:flutter_test/flutter_test.dart';
import 'package:ydan_biad_sms_sender/main.dart';
import 'package:ydan_biad_sms_sender/services/gateway_client.dart';

void main() {
  group('gateway error states stay distinct', () {
    test('rejected connection key is never an admin block', () {
      expect(
        gatewayAuthKindForError(401, '{"code":"invalid_gateway_key"}'),
        GatewayAuthKind.gatewayKeyRejected,
      );
      expect(
        gatewayBlockReasonForError(401, '{"code":"invalid_gateway_key"}'),
        isNull,
      );
      // Bare 401 (older server, no code) is the key check too.
      expect(gatewayAuthKindForError(401, 'Unauthorized'),
          GatewayAuthKind.gatewayKeyRejected);
      expect(
        gatewayAuthKindForError(503, '{"code":"gateway_key_not_configured"}'),
        GatewayAuthKind.gatewayKeyRejected,
      );
    });

    test('wrong device password is not a key failure or a block', () {
      expect(
        gatewayAuthKindForError(401, '{"code":"invalid_credentials"}'),
        GatewayAuthKind.invalidCredentials,
      );
      expect(
        gatewayBlockReasonForError(401, '{"code":"invalid_credentials"}'),
        isNull,
      );
    });

    test('login-required, pending and blocked map to their own states', () {
      expect(
        gatewayAuthKindForError(403, '{"code":"device_login_required"}'),
        GatewayAuthKind.loginRequired,
      );
      expect(
        gatewayAuthKindForError(403, '{"code":"device_pending_approval"}'),
        GatewayAuthKind.pendingApproval,
      );
      expect(
        gatewayBlockReasonForError(403, '{"code":"connection_blocked"}'),
        GatewayBlockReason.connectionBlocked,
      );
      expect(
        gatewayBlockReasonForError(403, '{"code":"device_deleted"}'),
        GatewayBlockReason.deviceDeleted,
      );
      expect(gatewayAuthKindForError(500, 'oops'), isNull);
    });

    test('every auth state has its own Arabic message', () {
      final messages =
          GatewayAuthKind.values.map(gatewayAuthMessage).toSet();
      expect(messages.length, GatewayAuthKind.values.length);
      expect(gatewayAuthMessage(GatewayAuthKind.gatewayKeyRejected),
          isNot(contains('أوقف مدير النظام')));
    });
  });

  group('log dedupe', () {
    test('identical consecutive entries are recognised as one state', () {
      final a = LogEntry(
          time: DateTime(2026, 12, 20, 16, 18),
          title: 'أوقف مدير النظام الاتصال بهذا الجهاز',
          detail: 'لن يتصل التطبيق…',
          isError: true);
      final b = LogEntry(
          time: DateTime(2026, 12, 20, 16, 19),
          title: a.title,
          detail: a.detail,
          isError: true);
      final c = LogEntry(
          time: b.time, title: 'تم منح الصلاحيات', detail: 'تم اكتشاف 1 شريحة.');
      expect(isSameLogEntry(a, b), isTrue);
      expect(isSameLogEntry(a, c), isFalse);
    });
  });
}
