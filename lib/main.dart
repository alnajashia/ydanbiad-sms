import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'services/gateway_client.dart';
import 'services/native_sms.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const YdanSmsSenderApp());
}

class YdanSmsSenderApp extends StatelessWidget {
  const YdanSmsSenderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'يد بيد SMS Sender',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF0F766E),
        brightness: Brightness.light,
      ),
      builder: (context, child) => Directionality(
        textDirection: TextDirection.rtl,
        child: child ?? const SizedBox.shrink(),
      ),
      home: const GatewayHomePage(),
    );
  }
}

class LogEntry {
  final DateTime time;
  final String title;
  final String detail;
  final bool isError;

  const LogEntry({
    required this.time,
    required this.title,
    required this.detail,
    this.isError = false,
  });
}

class GatewayHomePage extends StatefulWidget {
  const GatewayHomePage({super.key});

  @override
  State<GatewayHomePage> createState() => _GatewayHomePageState();
}

class _GatewayHomePageState extends State<GatewayHomePage> {
  static const _kBaseUrl = 'sms_gw_base_url';
  static const _kApiKey = 'sms_gw_api_key';
  static const _kLocalSim = 'sms_gw_local_sim';

  final _urlCtrl = TextEditingController(text: 'https://ydanbiad-gdlziw.cranl.net/api');
  final _keyCtrl = TextEditingController();

  bool _hasPerms = false;
  bool _running = false;
  bool _pollingNow = false;
  bool _testing = false;

  String _deviceName = 'Android';
  List<SimCardInfo> _sims = const [];
  int _localSimSlot = 1;
  GatewayConfig _remoteConfig = const GatewayConfig();

  int _sentCount = 0;
  int _failedCount = 0;
  DateTime? _lastPollAt;
  Timer? _timer;

  final List<LogEntry> _logs = [];

  /// Effective SIM slot respects the backend master override:
  /// - If backend sets `lockSimSelection == true`, phone selection is disabled
  ///   and `remoteConfig.preferredSimSlot` is enforced.
  /// - Otherwise, the phone user's local selection (`_localSimSlot`) is used.
  int? get _effectiveSimSlot {
    if (_remoteConfig.lockSimSelection) {
      return _remoteConfig.preferredSimSlot ?? 1;
    }
    return _localSimSlot;
  }

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _urlCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    final savedUrl = prefs.getString(_kBaseUrl);
    final savedKey = prefs.getString(_kApiKey);
    final savedSim = prefs.getInt(_kLocalSim);

    if (savedUrl != null && savedUrl.isNotEmpty) _urlCtrl.text = savedUrl;
    if (savedKey != null) _keyCtrl.text = savedKey;
    if (savedSim == 1 || savedSim == 2) _localSimSlot = savedSim!;

    final perms = await NativeSmsBridge.hasPermissions();
    final device = await NativeSmsBridge.getDeviceName();
    final sims = perms ? await NativeSmsBridge.getSimCards() : const <SimCardInfo>[];

    if (!mounted) return;
    setState(() {
      _hasPerms = perms;
      _deviceName = device;
      _sims = sims;
    });
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kBaseUrl, _urlCtrl.text.trim());
    await prefs.setString(_kApiKey, _keyCtrl.text.trim());
    await prefs.setInt(_kLocalSim, _localSimSlot);
  }

  void _addLog(String title, String detail, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _logs.insert(0, LogEntry(time: DateTime.now(), title: title, detail: detail, isError: isError));
      if (_logs.length > 60) _logs.removeLast();
    });
  }

  Future<void> _requestPermissions() async {
    final ok = await NativeSmsBridge.requestPermissions();
    final sims = ok ? await NativeSmsBridge.getSimCards() : const <SimCardInfo>[];
    if (!mounted) return;
    setState(() {
      _hasPerms = ok;
      _sims = sims;
    });
    _addLog(
      ok ? 'تم منح الصلاحيات' : 'الصلاحيات ناقصة',
      ok ? 'تم اكتشاف ${sims.length} شريحة اتصال.' : 'يرجى السماح بصلاحية إرسال الرسائل وحالة الهاتف.',
      isError: !ok,
    );
  }

  Future<void> _testConnection() async {
    if (_keyCtrl.text.trim().isEmpty) {
      _addLog('مفتاح البوابة مطلوب', 'أدخل SMS_GATEWAY_KEY المطابق لما في CranL.', isError: true);
      return;
    }
    await _saveSettings();
    setState(() => _testing = true);
    try {
      final client = GatewayClient(baseUrl: _urlCtrl.text.trim(), gatewayKey: _keyCtrl.text.trim());
      final cfg = await client.fetchConfig(deviceName: _deviceName, sims: _sims);
      if (!mounted) return;
      setState(() => _remoteConfig = cfg);
      _addLog(
        'نجح الاتصال بالسيرفر',
        cfg.lockSimSelection
            ? 'الشريحة مقفولة من السيرفر على SIM ${cfg.preferredSimSlot ?? 1}'
            : 'اختيار الشريحة متاح من الهاتف (فحص كل ${cfg.pollIntervalSeconds} ثوانٍ)',
      );
    } catch (e) {
      _addLog('فشل الاتصال بالسيرفر', e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _toggleGateway() async {
    if (_running) {
      _timer?.cancel();
      _timer = null;
      await NativeSmsBridge.stopForegroundService();
      if (!mounted) return;
      setState(() => _running = false);
      _addLog('تم إيقاف البوابة', 'لن يتم سحب أو إرسال رسائل جديدة.');
      return;
    }

    if (!_hasPerms) {
      await _requestPermissions();
      if (!_hasPerms) return;
    }
    if (_keyCtrl.text.trim().isEmpty) {
      _addLog('مفتاح البوابة مطلوب', 'أدخل SMS_GATEWAY_KEY أولاً.', isError: true);
      return;
    }

    await _saveSettings();
    await NativeSmsBridge.startForegroundService();
    setState(() => _running = true);
    _addLog('تم تشغيل البوابة', 'جاري مراقبة طابور رسائل يد بيد في الخلفية...');

    await _pollOnce();
    _scheduleNextPoll();
  }

  void _scheduleNextPoll() {
    _timer?.cancel();
    if (!_running) return;
    _timer = Timer(Duration(seconds: _remoteConfig.pollIntervalSeconds), () async {
      await _pollOnce();
      _scheduleNextPoll();
    });
  }

  Future<void> _pollOnce() async {
    if (!_running || _pollingNow) return;
    _pollingNow = true;
    try {
      final client = GatewayClient(baseUrl: _urlCtrl.text.trim(), gatewayKey: _keyCtrl.text.trim());
      final result = await client.fetchPending(deviceName: _deviceName, sims: _sims);

      if (mounted) {
        setState(() {
          _remoteConfig = result.config;
          _lastPollAt = DateTime.now();
        });
      }

      if (!result.config.enabled || result.messages.isEmpty) {
        return;
      }

      for (var i = 0; i < result.messages.length; i++) {
        if (!_running) break;
        final msg = result.messages[i];
        final targetSlot = _effectiveSimSlot;

        try {
          final usedSlot = await NativeSmsBridge.sendSms(
            phone: msg.recipientPhone,
            body: msg.body,
            simSlot: targetSlot,
          );
          await client.reportResult(
            messageId: msg.id,
            sent: true,
            deviceName: _deviceName,
            simSlot: usedSlot,
          );
          if (mounted) setState(() => _sentCount++);
          _addLog(
            'تم إرسال #${msg.id} إلى ${msg.recipientPhone}',
            'عبر SIM ${usedSlot ?? "الافتراضية"} (${msg.purpose})',
          );
        } catch (e) {
          if (mounted) setState(() => _failedCount++);
          _addLog('فشل إرسال #${msg.id}', e.toString(), isError: true);
          try {
            await client.reportResult(
              messageId: msg.id,
              sent: false,
              deviceName: _deviceName,
              simSlot: targetSlot,
              error: e.toString(),
            );
          } catch (_) {}
        }

        if (i < result.messages.length - 1) {
          await Future.delayed(Duration(milliseconds: _remoteConfig.sendDelayMs));
        }
      }
    } catch (e) {
      _addLog('خطأ أثناء الفحص', e.toString(), isError: true);
    } finally {
      _pollingNow = false;
    }
  }

  String _simLabel(int slot) {
    final match = _sims.where((s) => s.slot == slot).toList();
    if (match.isEmpty) return 'SIM $slot';
    final carrier = match.first.carrier.isNotEmpty ? match.first.carrier : match.first.displayName;
    return 'SIM $slot — $carrier';
  }

  @override
  Widget build(BuildContext context) {
    final lockedByServer = _remoteConfig.lockSimSelection;
    final activeSlot = _effectiveSimSlot;

    return Scaffold(
      appBar: AppBar(
        title: const Text('يد بيد SMS Sender'),
        actions: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Center(
              child: Chip(
                avatar: Icon(
                  _running ? Icons.wifi_tethering : Icons.portable_wifi_off,
                  size: 16,
                  color: _running ? Colors.green.shade800 : Colors.grey.shade700,
                ),
                label: Text(_running ? 'نشط' : 'متوقف'),
                backgroundColor: _running ? Colors.green.shade50 : Colors.grey.shade200,
              ),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Main Control Card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _StatTile(label: 'مرسلة', value: '$_sentCount', color: Colors.green),
                      _StatTile(label: 'فاشلة', value: '$_failedCount', color: Colors.red),
                      _StatTile(label: 'الشريحة الفعالة', value: 'SIM ${activeSlot ?? "-"}', color: Colors.teal),
                    ],
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _toggleGateway,
                    style: FilledButton.styleFrom(
                      backgroundColor: _running ? Colors.red.shade700 : const Color(0xFF0F766E),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    icon: Icon(_running ? Icons.stop_circle_outlined : Icons.play_arrow_rounded),
                    label: Text(_running ? 'إيقاف بوابة الإرسال' : 'تشغيل بوابة الإرسال في الخلفية'),
                  ),
                  if (_lastPollAt != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      'آخر تواصل مع السيرفر: ${_lastPollAt!.hour.toString().padLeft(2, '0')}:${_lastPollAt!.minute.toString().padLeft(2, '0')}:${_lastPollAt!.second.toString().padLeft(2, '0')}',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _requestPermissions,
                        icon: Icon(_hasPerms ? Icons.verified_user : Icons.security, size: 18),
                        label: Text(_hasPerms ? 'الصلاحيات مفعّلة' : 'منح صلاحيات SMS'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => NativeSmsBridge.requestIgnoreBatteryOptimizations(),
                        icon: const Icon(Icons.battery_saver, size: 18),
                        label: const Text('استثناء البطارية'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // SIM Selection Card (respects backend lock_sim_selection!)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        lockedByServer ? Icons.lock : Icons.sim_card,
                        color: lockedByServer ? Colors.red.shade700 : Colors.teal,
                      ),
                      const SizedBox(width: 8),
                      const Text('اختيار شريحة الإرسال (SIM)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: lockedByServer ? Colors.red.shade50 : Colors.teal.shade50,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      lockedByServer
                          ? 'تم قفل اختيار الشريحة من لوحة التحكم/الباك إند — الشريحة المفروضة حالياً هي: ${_simLabel(_remoteConfig.preferredSimSlot ?? 1)}'
                          : 'اختيار الشريحة مفتوح من الهاتف — يمكنك التبديل بين SIM 1 و SIM 2 بحرية.',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: lockedByServer ? Colors.red.shade900 : Colors.teal.shade900,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [1, 2].map((slot) {
                      final selected = activeSlot == slot;
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: ChoiceChip(
                            label: Text(_simLabel(slot), overflow: TextOverflow.ellipsis),
                            selected: selected,
                            onSelected: lockedByServer
                                ? null // Disabled completely when backend locks SIM selection!
                                : (_) async {
                                    setState(() => _localSimSlot = slot);
                                    await _saveSettings();
                                    _addLog('تم تغيير الشريحة محلياً', 'الإرسال الآن عبر ${_simLabel(slot)}');
                                  },
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // Server Settings Card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('إعدادات الاتصال بالسيرفر', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _urlCtrl,
                    textDirection: TextDirection.ltr,
                    decoration: const InputDecoration(
                      labelText: 'رابط الباك إند (API Base URL)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _keyCtrl,
                    textDirection: TextDirection.ltr,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'مفتاح البوابة (SMS_GATEWAY_KEY)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton.icon(
                    onPressed: _testing ? null : _testConnection,
                    icon: const Icon(Icons.cloud_done_outlined),
                    label: Text(_testing ? 'جاري الاختبار...' : 'حفظ واختبار الاتصال'),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // Live Log Card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('سجل الإرسال الحي', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 8),
                  if (_logs.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Center(child: Text('لا توجد عمليات بعد.', style: TextStyle(color: Colors.grey))),
                    )
                  else
                    ..._logs.map((entry) => ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            entry.isError ? Icons.error_outline : Icons.check_circle_outline,
                            color: entry.isError ? Colors.red : Colors.green,
                            size: 20,
                          ),
                          title: Text(entry.title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                          subtitle: Text(entry.detail, style: const TextStyle(fontSize: 12)),
                          trailing: Text(
                            '${entry.time.hour.toString().padLeft(2, '0')}:${entry.time.minute.toString().padLeft(2, '0')}',
                            style: const TextStyle(fontSize: 11, color: Colors.grey),
                          ),
                        )),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _StatTile({required this.label, required this.value, required this.color});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(value, style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: color)),
        Text(label, style: const TextStyle(fontSize: 12, color: Colors.grey)),
      ],
    );
  }
}
