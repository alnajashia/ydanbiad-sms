import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'native_sms.dart';

/// Why the system admin stopped this device from connecting.
enum GatewayBlockReason {
  /// Admin blocked this device (or all devices) from connecting.
  connectionBlocked,

  /// Admin deleted this device from the system.
  deviceDeleted,
}

/// Thrown when the system admin has fully blocked this device from
/// connecting to the server, or deleted it. Sending pauses, but the
/// enabled intent stays on: the background loop re-checks every few
/// minutes and resumes by itself when the admin allows it again.
class GatewayBlockedException implements Exception {
  final GatewayBlockReason reason;

  /// Arabic message sent by the server, when it sends one. It is
  /// shown to the user instead of being discarded.
  final String? serverMessage;

  const GatewayBlockedException([
    this.reason = GatewayBlockReason.connectionBlocked,
    this.serverMessage,
  ]);
}

/// Plain Arabic blocked-device message. The server's own Arabic
/// message comes first when it sent one, followed by what the user
/// must do; otherwise a complete local message is used.
String gatewayBlockedMessageArabic(
  GatewayBlockReason reason, {
  String? serverMessage,
}) {
  const action =
      'لن يرسل التطبيق أي رسالة حتى يسمح مدير النظام من جديد، وعندها سيستأنف الإرسال وحده دون الضغط على أي زر.';
  if (serverMessage != null && serverMessage.isNotEmpty) {
    return '$serverMessage\n$action';
  }
  return reason == GatewayBlockReason.deviceDeleted
      ? 'حذف مدير النظام هذا الجهاز من النظام. $action'
      : 'أوقف مدير النظام الاتصال بهذا الجهاز. $action';
}

/// Returns the block reason for a 403 gateway response, or null when
/// the response is not an admin block/delete.
GatewayBlockReason? gatewayBlockReasonForError(int statusCode, String body) {
  if (statusCode != 403) return null;
  try {
    final data = jsonDecode(body);
    if (data is! Map) return null;
    return switch (data['code']) {
      'device_deleted' => GatewayBlockReason.deviceDeleted,
      'connection_blocked' ||
      'sms_connection_blocked' => GatewayBlockReason.connectionBlocked,
      _ => null,
    };
  } catch (_) {
    return null;
  }
}

/// Why this device may not send yet. Each state has its own Arabic
/// message — a rejected connection key, a wrong device password, a
/// missing login and a pending approval must never be conflated with
/// each other or with an admin block.
enum GatewayAuthKind {
  loginRequired,
  pendingApproval,
  deviceMismatch,
  invalidCredentials,
  gatewayKeyRejected,
}

/// Plain Arabic message for each auth state, shown as-is in the app.
/// The server's own Arabic message wins when it sent one, so a
/// specific explanation from the system is never discarded.
String gatewayAuthMessage(GatewayAuthKind kind, {String? serverMessage}) =>
    (serverMessage != null && serverMessage.isNotEmpty)
    ? serverMessage
    : switch (kind) {
      GatewayAuthKind.loginRequired =>
        'يجب تسجيل الدخول بحساب الجهاز أولاً قبل أن يبدأ هذا الجهاز بالإرسال.',
      GatewayAuthKind.pendingApproval =>
        'تم تسجيل الدخول، والجهاز بانتظار سماح مدير النظام قبل أن يبدأ الإرسال.',
      GatewayAuthKind.deviceMismatch =>
        'هذا الحساب مرتبط بهاتف آخر، راجع مدير النظام.',
      GatewayAuthKind.invalidCredentials =>
        'اسم المستخدم أو كلمة المرور غير صحيحة.',
      GatewayAuthKind.gatewayKeyRejected =>
        'تعذر التحقق من اتصال التطبيق بالنظام، راجع مدير النظام.',
    };

/// Maps a gateway error response to its auth state, or null when the
/// response is not an auth state (network/server errors stay generic).
GatewayAuthKind? gatewayAuthKindForError(int statusCode, String body) {
  String? code;
  try {
    final data = jsonDecode(body);
    if (data is Map) code = data['code']?.toString();
  } catch (_) {}
  return switch (code) {
    'device_login_required' => GatewayAuthKind.loginRequired,
    'device_pending_approval' => GatewayAuthKind.pendingApproval,
    'device_mismatch' => GatewayAuthKind.deviceMismatch,
    'invalid_credentials' => GatewayAuthKind.invalidCredentials,
    'invalid_gateway_key' ||
    'gateway_key_not_configured' => GatewayAuthKind.gatewayKeyRejected,
    // A bare 401 from the gateway is the connection-key check (the
    // device login answers invalid_credentials with its own code),
    // never an admin block and never a wrong device password.
    _ => statusCode == 401 ? GatewayAuthKind.gatewayKeyRejected : null,
  };
}

class GatewayAuthException implements Exception {
  final GatewayAuthKind kind;

  /// Arabic message sent by the server, when it sends one.
  final String? serverMessage;

  const GatewayAuthException(this.kind, {this.serverMessage});
}

/// Any other error answer from the system (for example a server
/// fault or rejected data). It is never an internet problem: the
/// system answered, and its Arabic message is preserved when sent.
class GatewayServerException implements Exception {
  final int statusCode;
  final String? serverMessage;
  final String? code;

  const GatewayServerException(
    this.statusCode, {
    this.serverMessage,
    this.code,
  });
}

/// Plain Arabic message for a [GatewayServerException].
String gatewayServerMessageArabic(int statusCode, {String? serverMessage}) {
  if (serverMessage != null && serverMessage.isNotEmpty) {
    return serverMessage;
  }
  return switch (statusCode) {
    404 =>
      'لم يجد نظام يد بيد ما طلبه التطبيق. حاول من جديد، وإذا تكرر راجع مدير النظام.',
    409 =>
      'تعارض طلب التطبيق مع حالة مسجلة في نظام يد بيد. حاول من جديد، وإذا تكرر راجع مدير النظام.',
    422 =>
      'بعض البيانات المرسلة إلى نظام يد بيد غير صحيحة. راجع البيانات ثم حاول من جديد.',
    >= 500 =>
      'حدثت مشكلة في نظام يد بيد نفسه، وليست مشكلة في إنترنت الهاتف. انتظر قليلاً ثم حاول من جديد، وإذا تكررت راجع مدير النظام.',
    _ => 'رفض نظام يد بيد الطلب. حاول من جديد، وإذا تكرر راجع مدير النظام.',
  };
}

bool _containsArabic(String value) =>
    RegExp(r'[\u0600-\u06FF]').hasMatch(value);

String? _arabicText(Object? value) {
  if (value is! String) return null;
  final text = value.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (text.isEmpty || !_containsArabic(text)) return null;
  // A server message is one plain sentence for the user, never a
  // dump: cap it so a faulty answer cannot flood the screen.
  return text.length <= 280 ? text : '${text.substring(0, 280)}…';
}

/// The server's own Arabic explanation from an error body, or null
/// when it sent none. English text, codes and raw bodies are never
/// shown to the user; the app's plain Arabic message is used then.
/// Looks at `message`, `error`, and Laravel-style `errors` details.
String? gatewayArabicServerMessage(String body) {
  try {
    final data = jsonDecode(body);
    if (data is! Map) return null;
    for (final key in const ['message', 'error']) {
      final text = _arabicText(data[key]);
      if (text != null) return text;
    }
    final errors = data['errors'];
    if (errors is Map) {
      for (final value in errors.values) {
        if (value is List) {
          for (final item in value) {
            final text = _arabicText(item);
            if (text != null) return text;
          }
        } else {
          final text = _arabicText(value);
          if (text != null) return text;
        }
      }
    } else if (errors is List) {
      for (final item in errors) {
        final text = _arabicText(item);
        if (text != null) return text;
      }
    }
  } catch (_) {}
  return null;
}

/// Machine code from an error body, when the server sent one. Codes
/// decide which plain Arabic message to show; they are never shown.
String? gatewayServerCode(String body) {
  try {
    final data = jsonDecode(body);
    if (data is Map) return data['code']?.toString();
  } catch (_) {}
  return null;
}

/// Throws the distinct exception for a rate limit (429), an admin
/// block/delete, or an auth state, preserving the server's Arabic
/// message. Returns normally for success and for other errors.
void _throwIfKnownError(http.Response res) {
  final rateLimit = gatewayRateLimitForError(
    res.statusCode,
    res.body,
    retryAfterHeader: res.headers['retry-after'],
  );
  if (rateLimit != null) throw rateLimit;
  final serverMessage = gatewayArabicServerMessage(res.body);
  final reason = gatewayBlockReasonForError(res.statusCode, res.body);
  if (reason != null) throw GatewayBlockedException(reason, serverMessage);
  final kind = gatewayAuthKindForError(res.statusCode, res.body);
  if (kind != null) {
    throw GatewayAuthException(kind, serverMessage: serverMessage);
  }
}

/// Throws for every non-success answer, each with its own distinct
/// Arabic message: 429 rate limit, admin block, auth state, or a
/// server/data error. A server answer is never reported as an
/// internet problem.
void _throwIfError(http.Response res) {
  _throwIfKnownError(res);
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw GatewayServerException(
      res.statusCode,
      serverMessage: gatewayArabicServerMessage(res.body),
      code: gatewayServerCode(res.body),
    );
  }
}

/// Thrown on HTTP 429 from any gateway request: the system received
/// too many requests in a short time and stopped them temporarily.
/// This is not an internet problem and not an admin block.
/// [retryAfterSeconds] says how long to wait, so the screen can
/// count it down live instead of asking the user to guess.
class GatewayRateLimitException implements Exception {
  final int retryAfterSeconds;

  /// Arabic message sent by the server, when it sends one. It is
  /// shown with the live countdown appended, because any duration
  /// inside the static text would go stale as the seconds tick down.
  final String? serverMessage;

  /// Machine code from the server (for example `too_many_attempts`
  /// on login), when sent. Never shown to the user.
  final String? code;

  const GatewayRateLimitException({
    required this.retryAfterSeconds,
    this.serverMessage,
    this.code,
  });
}

/// Login name for the same 429 stop: too many wrong passwords stop
/// login for that account, and the login screen counts it down.
typedef GatewayTooManyAttemptsException = GatewayRateLimitException;

/// Wait used when a 429 arrives without any duration: the user is
/// still told a clear wait and the button still counts down, and a
/// fresh attempt after it re-reads the server's real remaining time.
const int gatewayDefaultLoginWaitSeconds = 60;

/// Same default wait for a 429 outside login.
const int gatewayDefaultRateLimitWaitSeconds = gatewayDefaultLoginWaitSeconds;

int? _secondsValue(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

/// Parses any 429 into [GatewayRateLimitException], or returns null
/// when the response is not a 429.
///
/// Duration order: body `retry_after_seconds` (then `retry_after`),
/// then the `Retry-After` header (integer seconds, as the backend
/// sends it, or an HTTP date), then
/// [gatewayDefaultRateLimitWaitSeconds]. The result is clamped to
/// 1 second .. 24 hours so the countdown always runs and ends.
GatewayRateLimitException? gatewayRateLimitForError(
  int statusCode,
  String body, {
  String? retryAfterHeader,
  DateTime? now,
}) {
  if (statusCode != 429) return null;
  int? seconds;
  try {
    final data = jsonDecode(body);
    if (data is Map) {
      seconds =
          _secondsValue(data['retry_after_seconds']) ??
          _secondsValue(data['retry_after']);
    }
  } catch (_) {}
  seconds ??= _secondsValue(retryAfterHeader);
  if (seconds == null && retryAfterHeader != null) {
    try {
      final until = HttpDate.parse(retryAfterHeader);
      seconds = until.difference(now ?? DateTime.now()).inSeconds;
    } catch (_) {}
  }
  return GatewayRateLimitException(
    retryAfterSeconds: (seconds ?? gatewayDefaultRateLimitWaitSeconds).clamp(
      1,
      24 * 60 * 60,
    ),
    serverMessage: gatewayArabicServerMessage(body),
    code: gatewayServerCode(body),
  );
}

/// Login name for [gatewayRateLimitForError].
GatewayTooManyAttemptsException? gatewayTooManyAttemptsForError(
  int statusCode,
  String body, {
  String? retryAfterHeader,
}) => gatewayRateLimitForError(
  statusCode,
  body,
  retryAfterHeader: retryAfterHeader,
);

/// Seconds still to wait until [until], rounded up so the countdown
/// shows 1 during the last partial second and 0 only once the wait
/// has really ended.
int loginWaitRemainingSeconds(DateTime until, DateTime now) {
  final millis = until.difference(now).inMilliseconds;
  if (millis <= 0) return 0;
  return (millis + 999) ~/ 1000;
}

String _arabicUnit(int value, String one, String two, String few, String many) {
  if (value == 1) return one;
  if (value == 2) return two;
  if (value >= 3 && value <= 10) return '$value $few';
  return '$value $many';
}

/// Plain Arabic duration, e.g. «45 ثانية», «دقيقتين و35 ثانية»,
/// «ساعة و5 دقائق». Zero parts are dropped, except that a zero wait
/// reads «0 ثانية».
String formatWaitDurationArabic(int totalSeconds) {
  final seconds = totalSeconds < 0 ? 0 : totalSeconds;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final rest = seconds % 60;
  final parts = <String>[
    if (hours > 0) _arabicUnit(hours, 'ساعة واحدة', 'ساعتين', 'ساعات', 'ساعة'),
    if (minutes > 0)
      _arabicUnit(minutes, 'دقيقة واحدة', 'دقيقتين', 'دقائق', 'دقيقة'),
    if (rest > 0 || (hours == 0 && minutes == 0))
      _arabicUnit(rest, 'ثانية واحدة', 'ثانيتين', 'ثوانٍ', 'ثانية'),
  ];
  return parts.join(' و');
}

/// Updating plain-Arabic login wait message for the countdown. The
/// server's Arabic message comes first when it sent one; the live
/// remaining time is always appended so it never goes stale.
String loginWaitMessageArabic(int remainingSeconds, {String? serverMessage}) =>
    '${(serverMessage != null && serverMessage.isNotEmpty) ? serverMessage : 'تم إيقاف تسجيل الدخول مؤقتاً لهذا الحساب بسبب كثرة المحاولات.'} '
    'يمكنك المحاولة من جديد بعد ${formatWaitDurationArabic(remainingSeconds)}.';

/// Updating plain-Arabic rate-limit message outside login: too many
/// requests in a short time, with the live remaining wait. It never
/// blames the internet and never sounds like an admin block.
String rateLimitWaitMessageArabic(
  int remainingSeconds, {
  String? serverMessage,
}) =>
    '${(serverMessage != null && serverMessage.isNotEmpty) ? serverMessage : 'وصلت طلبات كثيرة إلى نظام يد بيد في وقت قصير، فأوقفها مؤقتاً.'} '
    'يمكن المحاولة من جديد بعد ${formatWaitDurationArabic(remainingSeconds)}.';

/// Clock form of the countdown for the login button: `00:45`,
/// `02:35`, or `1:05:00` past an hour.
String formatCountdownClock(int totalSeconds) {
  final seconds = totalSeconds < 0 ? 0 : totalSeconds;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final rest = seconds % 60;
  String two(int value) => value.toString().padLeft(2, '0');
  return hours > 0
      ? '$hours:${two(minutes)}:${two(rest)}'
      : '${two(minutes)}:${two(rest)}';
}

/// True only when the request never got an answer from the system
/// (no connection, or it took too long). Only then may the app tell
/// the user to check the internet.
bool isGatewayNetworkError(Object error) =>
    error is TimeoutException ||
    error is SocketException ||
    error is http.ClientException;

/// Short plain-Arabic title for an error, distinct per cause: rate
/// limit, admin block, auth state, server fault, no connection, or
/// an unexpected app error are never conflated.
String gatewayErrorTitleArabic(Object error) => switch (error) {
  GatewayRateLimitException() => 'كثرة الطلبات — إيقاف مؤقت',
  GatewayBlockedException(reason: GatewayBlockReason.deviceDeleted) =>
    'حذف مدير النظام هذا الجهاز من النظام',
  GatewayBlockedException() => 'أوقف مدير النظام الاتصال بهذا الجهاز',
  GatewayAuthException(kind: GatewayAuthKind.gatewayKeyRejected) =>
    'تعذر التحقق من اتصال التطبيق',
  GatewayAuthException(kind: GatewayAuthKind.deviceMismatch) =>
    'هذا الحساب مرتبط بهاتف آخر',
  GatewayAuthException(kind: GatewayAuthKind.invalidCredentials) =>
    'بيانات دخول الجهاز غير صحيحة',
  GatewayAuthException(kind: GatewayAuthKind.pendingApproval) =>
    'بانتظار سماح مدير النظام',
  GatewayAuthException() => 'يلزم تسجيل دخول الجهاز',
  GatewayServerException(statusCode: >= 500) => 'مشكلة في نظام يد بيد',
  GatewayServerException() => 'رفض نظام يد بيد الطلب',
  TimeoutException() ||
  SocketException() ||
  http.ClientException() => 'تعذر الاتصال بنظام يد بيد',
  FormatException() => 'رد غير واضح من نظام يد بيد',
  _ => 'حدث خطأ غير متوقع',
};

/// Full plain-Arabic, actionable message for any gateway error.
/// Server Arabic messages are preserved; only a request that got no
/// answer at all is described as an internet problem.
String gatewayErrorMessageArabic(Object error) => switch (error) {
  GatewayRateLimitException(
    retryAfterSeconds: final seconds,
    serverMessage: final message,
  ) =>
    rateLimitWaitMessageArabic(seconds, serverMessage: message),
  GatewayBlockedException(reason: final reason, serverMessage: final message) =>
    gatewayBlockedMessageArabic(reason, serverMessage: message),
  GatewayAuthException(kind: final kind, serverMessage: final message) =>
    gatewayAuthMessage(kind, serverMessage: message),
  GatewayServerException(
    statusCode: final status,
    serverMessage: final message,
  ) =>
    gatewayServerMessageArabic(status, serverMessage: message),
  TimeoutException() =>
    'انتهت مهلة الاتصال بنظام يد بيد ولم يصل رد. تأكد من الإنترنت ثم حاول من جديد.',
  SocketException() || http.ClientException() =>
    'تعذر الوصول إلى نظام يد بيد. تأكد من الإنترنت ثم حاول من جديد.',
  FormatException() =>
    'وصل رد غير واضح من نظام يد بيد. حاول من جديد، وإذا تكرر راجع مدير النظام.',
  _ =>
    'حدث خطأ غير متوقع في التطبيق. حاول من جديد، وإذا تكرر راجع مدير النظام.',
};

class GatewayConfig {
  final bool enabled;
  final bool connectionBlocked;
  final int? preferredSimSlot; // 1, 2, or null
  final bool
  lockSimSelection; // true = backend forces preferredSimSlot & disables local picker
  final int pollIntervalSeconds;
  final int sendDelayMs;

  const GatewayConfig({
    this.enabled = true,
    this.connectionBlocked = false,
    this.preferredSimSlot = 1,
    this.lockSimSelection = false,
    this.pollIntervalSeconds = 5,
    this.sendDelayMs = 1500,
  });

  factory GatewayConfig.fromJson(Map<String, dynamic> json) {
    return GatewayConfig(
      enabled: json['enabled'] == true,
      connectionBlocked: json['connection_blocked'] == true,
      preferredSimSlot: (json['preferred_sim_slot'] as num?)?.toInt(),
      lockSimSelection: json['lock_sim_selection'] == true,
      pollIntervalSeconds:
          ((json['poll_interval_seconds'] as num?)?.toInt() ?? 5).clamp(3, 60),
      sendDelayMs: ((json['send_delay_ms'] as num?)?.toInt() ?? 1500).clamp(
        500,
        10000,
      ),
    );
  }
}

class PendingSms {
  final int id;
  final String recipientPhone;
  final String body;
  final String purpose;
  final int attempts;

  const PendingSms({
    required this.id,
    required this.recipientPhone,
    required this.body,
    required this.purpose,
    required this.attempts,
  });

  factory PendingSms.fromJson(Map<String, dynamic> json) {
    return PendingSms(
      id: (json['id'] as num).toInt(),
      recipientPhone: (json['recipient_phone'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
      purpose: (json['purpose'] ?? '').toString(),
      attempts: (json['attempts'] as num?)?.toInt() ?? 1,
    );
  }
}

class PollResult {
  final GatewayConfig config;
  final List<PendingSms> messages;

  /// Device name as set by the system admin, when the server sends it.
  final String? deviceName;

  const PollResult({
    required this.config,
    required this.messages,
    this.deviceName,
  });
}

/// Result of registering this phone as an SMS sending device.
class DeviceRegistration {
  /// Device name as set by the system admin (may differ from the
  /// phone model after the admin renames the device).
  final String? deviceName;

  /// Effective settings for this device (global + per-device).
  final GatewayConfig config;

  /// 'approved' or 'pending_approval' when the server sends it.
  final String? status;

  /// Device session token, when the server issues one.
  final String? deviceToken;

  const DeviceRegistration({
    required this.config,
    this.deviceName,
    this.status,
    this.deviceToken,
  });

  bool get isApproved => status == null || status == 'approved';
}

class GatewayClient {
  final String baseUrl;
  final String gatewayKey;

  /// Persistent UUID of this phone, sent as `X-SMS-DEVICE-ID` on every
  /// gateway request so the server knows which device is calling.
  String deviceUuid = '';

  /// Session token issued after a correct staff login and admin
  /// approval; sent as `X-SMS-DEVICE-TOKEN` on every request.
  String deviceToken = '';

  /// One persistent HTTP client reused for every request (connection
  /// keep-alive across polls) instead of a fresh client per call.
  final http.Client _httpClient;

  GatewayClient({
    required String baseUrl,
    required this.gatewayKey,
    http.Client? httpClient,
  })  : baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), ''),
        _httpClient = httpClient ?? http.Client();

  /// Closes the persistent HTTP client. Call when the owner is disposed;
  /// the client must not be used afterwards.
  void dispose() => _httpClient.close();

  Map<String, String> _headers(String deviceName) => {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
        'X-SMS-GATEWAY-KEY': gatewayKey,
        if (deviceUuid.isNotEmpty) 'X-SMS-DEVICE-ID': deviceUuid,
        if (deviceToken.isNotEmpty) 'X-SMS-DEVICE-TOKEN': deviceToken,
        'X-Device-Name': deviceName,
      };

  Future<GatewayConfig> fetchConfig({
    required String deviceName,
    required List<SimCardInfo> sims,
  }) async {
    final uri = Uri.parse('$baseUrl/sms-gateway/config').replace(
      queryParameters: {
      'device_name': deviceName,
      'available_sims': jsonEncode(sims.map((s) => s.toJson()).toList()),
      },
    );
    final res = await _httpClient
        .get(uri, headers: _headers(deviceName))
        .timeout(const Duration(seconds: 15));
    _throwIfError(res);
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return GatewayConfig.fromJson(
        ((data['config'] ?? data['settings']) as Map<String, dynamic>?) ??
          const {},
    );
  }

  Future<PollResult> fetchPending({
    required String deviceName,
    required List<SimCardInfo> sims,
    int limit = 10,
  }) async {
    final uri = Uri.parse('$baseUrl/sms-gateway/pending').replace(
      queryParameters: {
      'limit': '$limit',
      'device_name': deviceName,
      'available_sims': jsonEncode(sims.map((s) => s.toJson()).toList()),
      },
    );
    final res = await _httpClient
        .get(uri, headers: _headers(deviceName))
        .timeout(const Duration(seconds: 15));
    _throwIfError(res);
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final cfg = GatewayConfig.fromJson(
        ((data['config'] ?? data['settings']) as Map<String, dynamic>?) ??
          const {},
    );
    final device = data['device'] as Map<String, dynamic>?;
    final rawList = (data['messages'] as List<dynamic>?) ?? const [];
    final msgs = rawList
        .whereType<Map<String, dynamic>>()
        .map(PendingSms.fromJson)
        .toList();
    return PollResult(
      config: cfg,
      messages: msgs,
      deviceName: (device?['name'] as String?)?.trim(),
    );
  }

  /// Registers this phone as an SMS sending device (or refreshes its
  /// registration) and returns the effective settings for it.
  ///
  /// Throws [GatewayBlockedException] when the admin deleted this
  /// device or blocked its connection.
  Future<DeviceRegistration> registerDevice({
    required String deviceName,
    required List<SimCardInfo> sims,
    String appVersion = '1.0.0',
  }) async {
    final uri = Uri.parse('$baseUrl/sms-gateway/devices/register');
    final payload = <String, dynamic>{
      'device_uuid': deviceUuid,
      'name': deviceName,
      'available_sims': sims.map((s) => s.toJson()).toList(),
      'app_version': appVersion,
      'platform': 'android',
    };
    final res = await _httpClient
        .post(uri, headers: _headers(deviceName), body: jsonEncode(payload))
        .timeout(const Duration(seconds: 15));
    _throwIfError(res);
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final device = data['device'] as Map<String, dynamic>?;
    final settings =
        ((data['settings'] ?? data['config']) as Map<String, dynamic>?) ??
            const <String, dynamic>{};
    var config = GatewayConfig.fromJson(settings);
    // The device row itself may carry the per-device switch; sending is
    // allowed only when both the effective settings and the device are
    // enabled.
    if (device?['enabled'] == false && config.enabled) {
      config = GatewayConfig(
        enabled: false,
        connectionBlocked: config.connectionBlocked,
        preferredSimSlot: config.preferredSimSlot,
        lockSimSelection: config.lockSimSelection,
        pollIntervalSeconds: config.pollIntervalSeconds,
        sendDelayMs: config.sendDelayMs,
      );
    }
    if (device?['connection_blocked'] == true || config.connectionBlocked) {
      throw GatewayBlockedException(
        GatewayBlockReason.connectionBlocked,
        gatewayArabicServerMessage(res.body),
      );
    }
    final name = (device?['name'] as String?)?.trim();
    return DeviceRegistration(
      config: config,
      deviceName: (name == null || name.isEmpty) ? null : name,
      status: (data['status'] ?? device?['status'])?.toString(),
      deviceToken: (data['device_token'] as String?)?.trim(),
    );
  }

  /// Logs this device in with a staff username and password. The
  /// password is sent once and never stored. On correct credentials
  /// the device is either approved (with a session token) or waiting
  /// for the system admin to approve it.
  Future<DeviceRegistration> loginDevice({
    required String username,
    required String password,
    required String deviceName,
    required List<SimCardInfo> sims,
    String appVersion = '1.0.0',
  }) async {
    final uri = Uri.parse('$baseUrl/sms-gateway/devices/login');
    final payload = <String, dynamic>{
      'device_uuid': deviceUuid,
      'name': deviceName,
      'available_sims': sims.map((s) => s.toJson()).toList(),
      'app_version': appVersion,
      'platform': 'android',
      'username': username,
      'password': password,
    };
    final res = await _httpClient
        .post(uri, headers: _headers(deviceName), body: jsonEncode(payload))
        .timeout(const Duration(seconds: 15));
    // A 429 here means login is stopped for this account for a
    // while; an admin block and coded auth states are distinct too.
    // All keep the server's Arabic message and, for 429, the wait
    // duration the login screen counts down live.
    _throwIfKnownError(res);
    if (res.statusCode == 409) {
      throw GatewayAuthException(
        GatewayAuthKind.deviceMismatch,
        serverMessage: gatewayArabicServerMessage(res.body),
      );
    }
    if (res.statusCode == 422) {
      throw GatewayAuthException(
        GatewayAuthKind.invalidCredentials,
        serverMessage: gatewayArabicServerMessage(res.body),
      );
    }
    _throwIfError(res);
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final device = data['device'] as Map<String, dynamic>?;
    final settings =
        ((data['settings'] ?? data['config']) as Map<String, dynamic>?) ??
            const <String, dynamic>{};
    final name = (device?['name'] as String?)?.trim();
    return DeviceRegistration(
      config: GatewayConfig.fromJson(settings),
      deviceName: (name == null || name.isEmpty) ? null : name,
      status: (data['status'] ?? device?['status'])?.toString(),
      deviceToken: (data['device_token'] as String?)?.trim(),
    );
  }

  Future<void> reportResult({
    required int messageId,
    required bool sent,
    required String deviceName,
    int? simSlot,
    String? error,
  }) async {
    final uri = Uri.parse('$baseUrl/sms-gateway/$messageId/report');
    final payload = <String, dynamic>{
      'status': sent ? 'sent' : 'failed',
      if (simSlot != null) 'sim_slot': simSlot,
      if (error != null && error.isNotEmpty) 'error': error,
    };
    final res = await _httpClient
        .post(uri, headers: _headers(deviceName), body: jsonEncode(payload))
        .timeout(const Duration(seconds: 15));
    _throwIfError(res);
  }
}
