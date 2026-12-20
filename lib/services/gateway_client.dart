import 'dart:convert';
import 'package:http/http.dart' as http;
import 'native_sms.dart';

/// Thrown when the system admin has fully blocked this app from
/// connecting to the server (total stop). The app must stop polling
/// and sending until the admin allows it again and the user restarts.
class GatewayBlockedException implements Exception {
  const GatewayBlockedException();
}

bool _isBlocked(http.Response res) {
  if (res.statusCode != 403) return false;
  try {
    final data = jsonDecode(res.body);
    return data is Map && data['code'] == 'sms_connection_blocked';
  } catch (_) {
    return false;
  }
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

  const PollResult({required this.config, required this.messages});
}

class GatewayClient {
  final String baseUrl;
  final String gatewayKey;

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
    if (_isBlocked(res)) throw const GatewayBlockedException();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('HTTP ${res.statusCode}: ${res.body}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return GatewayConfig.fromJson((data['config'] as Map<String, dynamic>?) ?? const {});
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
    if (_isBlocked(res)) throw const GatewayBlockedException();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('HTTP ${res.statusCode}: ${res.body}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final cfg = GatewayConfig.fromJson((data['config'] as Map<String, dynamic>?) ?? const {});
    final rawList = (data['messages'] as List<dynamic>?) ?? const [];
    final msgs = rawList
        .whereType<Map<String, dynamic>>()
        .map(PendingSms.fromJson)
        .toList();
    return PollResult(config: cfg, messages: msgs);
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
    if (_isBlocked(res)) throw const GatewayBlockedException();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('Report HTTP ${res.statusCode}');
    }
  }
}
