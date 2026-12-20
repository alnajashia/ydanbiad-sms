import 'dart:convert';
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
/// connecting to the server, or deleted it. The app must stop polling
/// and sending completely and must not retry on its own; the user can
/// press «بدء الإرسال» again after the admin allows the connection.
class GatewayBlockedException implements Exception {
  final GatewayBlockReason reason;

  const GatewayBlockedException(
      [this.reason = GatewayBlockReason.connectionBlocked]);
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
      'sms_connection_blocked' =>
        GatewayBlockReason.connectionBlocked,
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
String gatewayAuthMessage(GatewayAuthKind kind) => switch (kind) {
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
    'gateway_key_not_configured' =>
      GatewayAuthKind.gatewayKeyRejected,
    // A bare 401 from the gateway is the connection-key check (the
    // device login answers invalid_credentials with its own code),
    // never an admin block and never a wrong device password.
    _ => statusCode == 401 ? GatewayAuthKind.gatewayKeyRejected : null,
  };
}

void _throwIfBlocked(http.Response res) {
  final reason = gatewayBlockReasonForError(res.statusCode, res.body);
  if (reason != null) throw GatewayBlockedException(reason);
  final kind = gatewayAuthKindForError(res.statusCode, res.body);
  if (kind != null) throw GatewayAuthException(kind);
}

class GatewayAuthException implements Exception {
  final GatewayAuthKind kind;
  const GatewayAuthException(this.kind);
}

class GatewayConfig {
  final bool enabled;
  final bool connectionBlocked;
  final int? preferredSimSlot; // 1, 2, or null
  final bool lockSimSelection; // true = backend forces preferredSimSlot & disables local picker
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
      pollIntervalSeconds: ((json['poll_interval_seconds'] as num?)?.toInt() ?? 5).clamp(3, 60),
      sendDelayMs: ((json['send_delay_ms'] as num?)?.toInt() ?? 1500).clamp(500, 10000),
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

  const PollResult(
      {required this.config, required this.messages, this.deviceName});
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
    final uri = Uri.parse('$baseUrl/sms-gateway/config').replace(queryParameters: {
      'device_name': deviceName,
      'available_sims': jsonEncode(sims.map((s) => s.toJson()).toList()),
    });
    final res = await _httpClient.get(uri, headers: _headers(deviceName)).timeout(const Duration(seconds: 15));
    _throwIfBlocked(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('HTTP ${res.statusCode}: ${res.body}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return GatewayConfig.fromJson(
        ((data['config'] ?? data['settings']) as Map<String, dynamic>?) ??
            const {});
  }

  Future<PollResult> fetchPending({
    required String deviceName,
    required List<SimCardInfo> sims,
    int limit = 10,
  }) async {
    final uri = Uri.parse('$baseUrl/sms-gateway/pending').replace(queryParameters: {
      'limit': '$limit',
      'device_name': deviceName,
      'available_sims': jsonEncode(sims.map((s) => s.toJson()).toList()),
    });
    final res = await _httpClient.get(uri, headers: _headers(deviceName)).timeout(const Duration(seconds: 15));
    _throwIfBlocked(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('HTTP ${res.statusCode}: ${res.body}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final cfg = GatewayConfig.fromJson(
        ((data['config'] ?? data['settings']) as Map<String, dynamic>?) ??
            const {});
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
    _throwIfBlocked(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('Register HTTP ${res.statusCode}');
    }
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
      throw const GatewayBlockedException();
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
    _throwIfBlocked(res);
    if (res.statusCode == 409) {
      throw const GatewayAuthException(GatewayAuthKind.deviceMismatch);
    }
    if (res.statusCode == 422) {
      throw const GatewayAuthException(GatewayAuthKind.invalidCredentials);
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('Login HTTP ${res.statusCode}');
    }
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
    _throwIfBlocked(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('Report HTTP ${res.statusCode}');
    }
  }
}
