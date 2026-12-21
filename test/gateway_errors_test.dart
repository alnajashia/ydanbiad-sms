import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
      expect(
        gatewayAuthKindForError(401, 'Unauthorized'),
        GatewayAuthKind.gatewayKeyRejected,
      );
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
      final messages = GatewayAuthKind.values.map(gatewayAuthMessage).toSet();
      expect(messages.length, GatewayAuthKind.values.length);
      expect(
        gatewayAuthMessage(GatewayAuthKind.gatewayKeyRejected),
        isNot(contains('أوقف مدير النظام')),
      );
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
        gatewayTooManyAttemptsForError(
          429,
          '{"retry_after_seconds":"12"}',
        )!.retryAfterSeconds,
        12,
      );
      expect(
        gatewayTooManyAttemptsForError(
          429,
          'Too Many Attempts.',
        )!.retryAfterSeconds,
        gatewayDefaultLoginWaitSeconds,
      );
    });

    test('only 429 is a login stop, and the wait is clamped', () {
      expect(
        gatewayTooManyAttemptsForError(401, '{"code":"invalid_credentials"}'),
        isNull,
      );
      expect(gatewayTooManyAttemptsForError(403, '{}'), isNull);
      expect(
        gatewayTooManyAttemptsForError(
          429,
          '{"retry_after_seconds":0}',
        )!.retryAfterSeconds,
        1,
      );
      expect(
        gatewayTooManyAttemptsForError(
          429,
          '{"retry_after_seconds":999999}',
        )!.retryAfterSeconds,
        24 * 60 * 60,
      );
    });

    test('remaining seconds round up and end at zero', () {
      final until = DateTime(2026, 12, 20, 17, 5);
      expect(
          loginWaitRemainingSeconds(
          until,
          until.subtract(const Duration(seconds: 45)),
        ),
        45,
      );
      expect(
          loginWaitRemainingSeconds(
          until,
          until.subtract(const Duration(milliseconds: 1500)),
        ),
        2,
      );
      expect(loginWaitRemainingSeconds(until, until), 0);
      expect(
        loginWaitRemainingSeconds(until, until.add(const Duration(seconds: 3))),
        0,
      );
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
        throwsA(
          isA<GatewayTooManyAttemptsException>().having(
            (e) => e.retryAfterSeconds,
            'retryAfterSeconds',
            120,
          ),
        ),
      );
    });
  });

  group('rate limit on every gateway request', () {
    GatewayClient clientReturning(
      int status,
      String body, {
      Map<String, String> headers = const {},
    }) => GatewayClient(
      baseUrl: 'https://example.invalid/api',
      gatewayKey: 'test-key',
      httpClient: MockClient(
        (request) async => http.Response(
          body,
          status,
          headers: {
            'content-type': 'application/json; charset=utf-8',
            ...headers,
          },
        ),
      ),
    );

    final throttleBody = jsonEncode({
      'code': 'too_many_requests',
      'message': 'طلبات كثيرة في وقت قصير، انتظر قليلاً.',
      'retry_after_seconds': 90,
    });

    test(
      '429 polling/register/report/config is a rate limit, not internet',
      () async {
        final calls = <Future<dynamic> Function(GatewayClient)>[
          (c) => c.fetchPending(deviceName: 'test', sims: const []),
          (c) => c.fetchConfig(deviceName: 'test', sims: const []),
          (c) => c.registerDevice(deviceName: 'test', sims: const []),
          (c) => c.reportResult(messageId: 1, sent: true, deviceName: 'test'),
        ];
        for (final call in calls) {
          final client = clientReturning(
            429,
            throttleBody,
            headers: {'retry-after': '90'},
          );
          addTearDown(client.dispose);
          await expectLater(
            call(client),
            throwsA(
              isA<GatewayRateLimitException>()
                  .having((e) => e.retryAfterSeconds, 'seconds', 90)
                  .having(
                    (e) => e.serverMessage,
                    'serverMessage',
                    contains('طلبات كثيرة'),
                  ),
            ),
          );
        }
      },
    );

    test('rate-limit message keeps server Arabic and counts down live', () {
      final message = rateLimitWaitMessageArabic(
        90,
        serverMessage: 'طلبات كثيرة في وقت قصير، انتظر قليلاً.',
      );
      expect(message, contains('طلبات كثيرة'));
      expect(message, contains('دقيقة واحدة و30 ثانية'));
      expect(message, isNot(contains('الإنترنت')));
      expect(rateLimitWaitMessageArabic(89), contains('دقيقة واحدة و29 ثانية'));
      expect(
        gatewayErrorTitleArabic(
          const GatewayRateLimitException(retryAfterSeconds: 5),
        ),
        contains('كثرة الطلبات'),
      );
    });

    test('Retry-After as HTTP date still gives a wait', () {
      final now = DateTime.now().toUtc();
      final error = gatewayRateLimitForError(
        429,
        '{}',
        retryAfterHeader: HttpDate.format(
          now.add(const Duration(seconds: 120)),
        ),
        now: now,
      );
      expect(error!.retryAfterSeconds, inInclusiveRange(118, 120));
    });
  });

  group('Arabic server messages are preserved', () {
    test('message, error and validation details are read', () {
      expect(
        gatewayArabicServerMessage('{"message":"رسالة من النظام"}'),
        'رسالة من النظام',
      );
      expect(gatewayArabicServerMessage('{"error":"سبب واضح"}'), 'سبب واضح');
      expect(
        gatewayArabicServerMessage(
          '{"message":"The given data was invalid.","errors":{"username":["اسم المستخدم مطلوب."]}}',
        ),
        'اسم المستخدم مطلوب.',
      );
    });

    test('English, codes and raw bodies are never shown', () {
      expect(gatewayArabicServerMessage('{"message":"Server Error"}'), isNull);
      expect(gatewayArabicServerMessage('Too Many Attempts.'), isNull);
      expect(gatewayArabicServerMessage('{"code":"x"}'), isNull);
    });

    test('blocked and auth errors carry the server Arabic message', () async {
      final blocked = GatewayClient(
        baseUrl: 'https://example.invalid/api',
        gatewayKey: 'test-key',
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'code': 'connection_blocked',
              'message': 'أوقف مدير النظام هذا الجهاز حتى إشعار آخر.',
            }),
            403,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      addTearDown(blocked.dispose);
      await expectLater(
        blocked.fetchPending(deviceName: 'test', sims: const []),
        throwsA(
          isA<GatewayBlockedException>().having(
            (e) => gatewayErrorMessageArabic(e),
            'message',
            allOf(contains('حتى إشعار آخر'), contains('سيستأنف الإرسال وحده')),
          ),
        ),
      );

      final auth = GatewayClient(
        baseUrl: 'https://example.invalid/api',
        gatewayKey: 'test-key',
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'code': 'invalid_credentials',
              'message': 'كلمة المرور التي أدخلتها غير صحيحة، راجعها.',
            }),
            401,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      addTearDown(auth.dispose);
      await expectLater(
        auth.loginDevice(
          username: '781000000',
          password: 'wrong',
          deviceName: 'test',
          sims: const [],
        ),
        throwsA(
          isA<GatewayAuthException>().having(
            (e) => gatewayErrorMessageArabic(e),
            'message',
            contains('راجعها'),
          ),
        ),
      );
    });

    test('server fault keeps Arabic, else says server not internet', () async {
      GatewayClient failing(String body) => GatewayClient(
        baseUrl: 'https://example.invalid/api',
        gatewayKey: 'test-key',
        httpClient: MockClient(
          (_) async => http.Response(
            body,
            500,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      final arabic = failing('{"message":"النظام مشغول الآن، انتظر دقيقة."}');
      addTearDown(arabic.dispose);
      await expectLater(
        arabic.fetchPending(deviceName: 'test', sims: const []),
        throwsA(
          isA<GatewayServerException>().having(
            (e) => gatewayErrorMessageArabic(e),
            'message',
            contains('النظام مشغول'),
          ),
        ),
      );
      final english = failing('{"message":"Server Error"}');
      addTearDown(english.dispose);
      await expectLater(
        english.fetchPending(deviceName: 'test', sims: const []),
        throwsA(
          isA<GatewayServerException>().having(
            (e) => gatewayErrorMessageArabic(e),
            'message',
            allOf(
              contains('مشكلة في نظام يد بيد'),
              contains('ليست مشكلة في إنترنت'),
            ),
          ),
        ),
      );
    });
  });

  group('only no-answer errors blame the internet', () {
    test('timeout and socket errors are internet problems', () {
      expect(
        gatewayErrorMessageArabic(TimeoutException('x')),
        contains('الإنترنت'),
      );
      expect(
        gatewayErrorMessageArabic(const SocketException('failed host lookup')),
        contains('الإنترنت'),
      );
      expect(isGatewayNetworkError(TimeoutException('x')), isTrue);
    });

    test('unclear answer and unexpected errors are not internet', () {
      expect(
        gatewayErrorMessageArabic(const FormatException('bad json')),
        isNot(contains('تأكد من الإنترنت')),
      );
      expect(
        gatewayErrorMessageArabic(StateError('boom')),
        isNot(contains('تأكد من الإنترنت')),
      );
      expect(isGatewayNetworkError(const GatewayServerException(500)), isFalse);
    });
  });

  group('log dedupe', () {
    test('identical consecutive entries are recognised as one state', () {
      final a = LogEntry(
          time: DateTime(2026, 12, 20, 16, 18),
          title: 'أوقف مدير النظام الاتصال بهذا الجهاز',
          detail: 'لن يتصل التطبيق…',
        isError: true,
      );
      final b = LogEntry(
          time: DateTime(2026, 12, 20, 16, 19),
          title: a.title,
          detail: a.detail,
        isError: true,
      );
      final c = LogEntry(
        time: b.time,
        title: 'تم منح الصلاحيات',
        detail: 'تم اكتشاف 1 شريحة.',
      );
      expect(isSameLogEntry(a, b), isTrue);
      expect(isSameLogEntry(a, c), isFalse);
    });
  });
}
