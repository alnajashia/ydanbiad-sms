import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

  group('login too-many-attempts countdown', () {
    test('429 contract body gives the wait duration and message', () {
      final error = gatewayTooManyAttemptsForError(
        429,
        jsonEncode({
          'code': 'too_many_attempts',
          'message': 'تم إيقاف تسجيل الدخول مؤقتاً لهذا الحساب.',
          'retry_after_seconds': 45,
        }),
        retryAfterHeader: '45',
      );
      expect(error, isNotNull);
      expect(error!.retryAfterSeconds, 45);
      expect(error.serverMessage, contains('إيقاف تسجيل الدخول'));
    });

    test('body duration wins over the header, header is the fallback', () {
      expect(
        gatewayTooManyAttemptsForError(
          429,
          '{"code":"too_many_attempts","retry_after_seconds":30}',
          retryAfterHeader: '90',
        )!.retryAfterSeconds,
        30,
      );
      expect(
        gatewayTooManyAttemptsForError(
          429,
          '{"code":"too_many_attempts"}',
          retryAfterHeader: '90',
        )!.retryAfterSeconds,
        90,
      );
      // String seconds and a missing duration both still count down.
      expect(
        gatewayTooManyAttemptsForError(429, '{"retry_after_seconds":"12"}')!
            .retryAfterSeconds,
        12,
      );
      expect(
        gatewayTooManyAttemptsForError(429, 'Too Many Attempts.')!
            .retryAfterSeconds,
        gatewayDefaultLoginWaitSeconds,
      );
    });

    test('only 429 is a login stop, and the wait is clamped', () {
      expect(
          gatewayTooManyAttemptsForError(
              401, '{"code":"invalid_credentials"}'),
          isNull);
      expect(gatewayTooManyAttemptsForError(403, '{}'), isNull);
      expect(
        gatewayTooManyAttemptsForError(429, '{"retry_after_seconds":0}')!
            .retryAfterSeconds,
        1,
      );
      expect(
        gatewayTooManyAttemptsForError(429, '{"retry_after_seconds":999999}')!
            .retryAfterSeconds,
        24 * 60 * 60,
      );
    });

    test('remaining seconds round up and end at zero', () {
      final until = DateTime(2026, 12, 20, 17, 5);
      expect(
          loginWaitRemainingSeconds(
              until, until.subtract(const Duration(seconds: 45))),
          45);
      expect(
          loginWaitRemainingSeconds(
              until, until.subtract(const Duration(milliseconds: 1500))),
          2);
      expect(loginWaitRemainingSeconds(until, until), 0);
      expect(
          loginWaitRemainingSeconds(
              until, until.add(const Duration(seconds: 3))),
          0);
    });

    test('Arabic wait message tells the duration and updates', () {
      expect(loginWaitMessageArabic(45), contains('45 ثانية'));
      expect(loginWaitMessageArabic(44), contains('44 ثانية'));
      expect(loginWaitMessageArabic(1), contains('ثانية واحدة'));
      expect(loginWaitMessageArabic(2), contains('ثانيتين'));
      expect(loginWaitMessageArabic(60), contains('دقيقة واحدة'));
      expect(loginWaitMessageArabic(155), contains('دقيقتين و35 ثانية'));
      expect(loginWaitMessageArabic(300), contains('5 دقائق'));
      expect(loginWaitMessageArabic(3900), contains('ساعة واحدة و5 دقائق'));
      expect(loginWaitMessageArabic(45), contains('لهذا الحساب'));
    });

    test('button clock counts down in mm:ss form', () {
      expect(formatCountdownClock(45), '00:45');
      expect(formatCountdownClock(155), '02:35');
      expect(formatCountdownClock(3900), '1:05:00');
      expect(formatCountdownClock(0), '00:00');
    });

    test('loginDevice throws the wait on a 429 response', () async {
      final client = GatewayClient(
        baseUrl: 'https://example.invalid/api',
        gatewayKey: 'test-key',
        httpClient: MockClient((request) async {
          expect(request.url.path, endsWith('/sms-gateway/devices/login'));
          return http.Response(
            jsonEncode({
              'code': 'too_many_attempts',
              'message': 'تم إيقاف تسجيل الدخول مؤقتاً لهذا الحساب.',
              'retry_after_seconds': 120,
            }),
            429,
            headers: {
              'retry-after': '120',
              'content-type': 'application/json; charset=utf-8',
            },
          );
        }),
      );
      addTearDown(client.dispose);
      await expectLater(
        client.loginDevice(
          username: '781000000',
          password: 'wrong',
          deviceName: 'test',
          sims: const [],
        ),
        throwsA(isA<GatewayTooManyAttemptsException>()
            .having((e) => e.retryAfterSeconds, 'retryAfterSeconds', 120)),
      );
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
