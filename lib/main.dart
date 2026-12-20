import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'config.dart';
import 'services/device_identity.dart';
import 'services/gateway_client.dart';
import 'services/native_sms.dart';
import 'widgets/app_lottie.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const YdanSmsSenderApp());
}

class YdanSmsSenderApp extends StatefulWidget {
  const YdanSmsSenderApp({super.key});

  @override
  State<YdanSmsSenderApp> createState() => _YdanSmsSenderAppState();
}

class _YdanSmsSenderAppState extends State<YdanSmsSenderApp> {
  static const _kThemeMode = 'sms_theme_mode';

  // Follows the phone by default; the in-app toggle cycles
  // system -> light -> dark and the choice is persisted.
  ThemeMode _themeMode = ThemeMode.system;

  @override
  void initState() {
    super.initState();
    _loadThemeMode();
  }

  Future<void> _loadThemeMode() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_kThemeMode);
    if (!mounted || saved == null) return;
    setState(() {
      _themeMode = switch (saved) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
    });
  }

  Future<void> _cycleThemeMode() async {
    final next = switch (_themeMode) {
      ThemeMode.system => ThemeMode.light,
      ThemeMode.light => ThemeMode.dark,
      ThemeMode.dark => ThemeMode.system,
    };
    setState(() => _themeMode = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kThemeMode, next.name);
  }

  ThemeData _theme(Brightness brightness) => ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFF05A1A),
          brightness: brightness,
        ),
        scaffoldBackgroundColor: brightness == Brightness.dark
            ? const Color(0xFF14161B)
            : const Color(0xFFFFFBF7),
        brightness: brightness,
      );

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'يدبيد مرسل الرسائل',
      debugShowCheckedModeBanner: false,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      themeMode: _themeMode,
      builder: (context, child) => Directionality(
        textDirection: TextDirection.rtl,
        child: child ?? const SizedBox.shrink(),
      ),
      home: GatewayHomePage(
        themeMode: _themeMode,
        onCycleThemeMode: _cycleThemeMode,
      ),
    );
  }
}

/// Masks the middle digits of a phone number for display in the UI log,
/// e.g. `781***009`. The full number is never shown on screen.
String maskPhoneForLog(String phone) {
  final value = phone.trim();
  if (value.length <= 4) return '****';
  if (value.length <= 7) {
    return '${value.substring(0, 1)}${'*' * (value.length - 3)}'
        '${value.substring(value.length - 2)}';
  }
  return '${value.substring(0, 3)}${'*' * (value.length - 6)}'
      '${value.substring(value.length - 3)}';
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

/// True when two log entries say exactly the same thing, so a state
/// that repeats every poll (blocked, waiting, offline) is logged
/// once with its latest time instead of flooding «آخر العمليات».
bool isSameLogEntry(LogEntry a, LogEntry b) =>
    a.title == b.title && a.detail == b.detail && a.isError == b.isError;

class GatewayHomePage extends StatefulWidget {
  const GatewayHomePage({
    super.key,
    required this.themeMode,
    required this.onCycleThemeMode,
  });

  final ThemeMode themeMode;
  final VoidCallback onCycleThemeMode;

  @override
  State<GatewayHomePage> createState() => _GatewayHomePageState();
}

class _GatewayHomePageState extends State<GatewayHomePage> {
  static const _kLocalSim = 'sms_gw_local_sim';

  bool _hasPerms = false;
  bool _batteryOk = false;
  bool _running = false;
  bool _pollingNow = false;
  bool _testing = false;
  bool _blockedByAdmin = false;
  bool _deletedByAdmin = false;

  /// Arabic message the server sent with the admin block, if any.
  String? _blockedServerMessage;

  /// Temporary rate-limit stop (HTTP 429) outside login: too many
  /// requests in a short time. Counted down live on screen; polling
  /// pauses and resumes by itself when it ends. Never described as
  /// an internet problem or an admin block.
  int _rateLimitSeconds = 0;
  DateTime? _rateLimitUntil;
  Timer? _rateLimitTimer;
  String? _rateLimitServerMessage;
  int _pollCount = 0;

  /// Session state: the device may not send until a correct staff
  /// login AND approval by the system admin.
  bool _checkingSession = true;
  bool _approved = false;
  bool _pendingApproval = false;
  bool _loggingIn = false;
  bool _showPassword = false;
  String? _loginError;

  /// Temporary login stop after too many wrong passwords. The block
  /// is per account/phone, so it is tied to the username that was
  /// stopped: the countdown disables login only while that same
  /// account is typed, and typing a different account re-enables it.
  int _loginWaitSeconds = 0;
  String? _loginWaitUsername;
  DateTime? _loginWaitUntil;
  String? _loginWaitServerMessage;
  Timer? _loginWaitTimer;
  Timer? _approvalTimer;
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  static const _secureStorage = FlutterSecureStorage();
  static const _kDeviceToken = 'sms_device_token';

  String _deviceName = 'هاتف أندرويد';

  /// Name shown for this device; the system admin may rename it, and
  /// the new name arrives with the registration response.
  String? _displayName;
  List<SimCardInfo> _sims = const [];
  int _localSimSlot = 1;
  GatewayConfig _remoteConfig = const GatewayConfig();

  int _sentCount = 0;
  int _failedCount = 0;
  DateTime? _lastPollAt;
  Timer? _timer;

  final List<LogEntry> _logs = [];

  /// Single persistent gateway client for the page's lifetime; its inner
  /// HTTP client is closed in [dispose].
  late final GatewayClient _client = GatewayClient(
    baseUrl: AppConfig.baseUrl,
    gatewayKey: AppConfig.gatewayKey,
  );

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
    _approvalTimer?.cancel();
    _loginWaitTimer?.cancel();
    _rateLimitTimer?.cancel();
    _usernameController.dispose();
    _passwordController.dispose();
    _client.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    _client.deviceUuid = await DeviceIdentity.loadOrCreate();
    final prefs = await SharedPreferences.getInstance();
    final savedSim = prefs.getInt(_kLocalSim);

    if (savedSim == 1 || savedSim == 2) _localSimSlot = savedSim!;

    final perms = await NativeSmsBridge.hasPermissions();
    final batteryOk = await NativeSmsBridge.isIgnoringBatteryOptimizations();
    final device = await NativeSmsBridge.getDeviceName();
    final sims = perms
        ? await NativeSmsBridge.getSimCards()
        : const <SimCardInfo>[];

    _client.deviceToken = await _secureStorage.read(key: _kDeviceToken) ?? '';

    if (!mounted) return;
    setState(() {
      _hasPerms = perms;
      _batteryOk = batteryOk;
      _deviceName = (device.trim().isEmpty || device == 'Android Device')
          ? 'هاتف أندرويد'
          : device.trim();
      _sims = sims;
    });
    await _restoreSession();
  }

  Future<void> _storeToken(String? token) async {
    if (token == null || token.isEmpty) return;
    _client.deviceToken = token;
    await _secureStorage.write(key: _kDeviceToken, value: token);
  }

  /// With a stored token, ask the server whether this device is
  /// approved. Without one, the login screen comes first.
  Future<void> _restoreSession() async {
    if (_client.deviceToken.isEmpty) {
      if (mounted) setState(() => _checkingSession = false);
      return;
    }
    try {
      final registration = await _client.registerDevice(
        deviceName: _deviceName,
        sims: _sims,
      );
      await _storeToken(registration.deviceToken);
      if (!mounted) return;
      _applyRegistration(registration);
      setState(() {
        _checkingSession = false;
        _approved = registration.isApproved;
        _pendingApproval = !registration.isApproved;
      });
      if (_pendingApproval) _startApprovalPolling();
    } on GatewayAuthException catch (e) {
      await _handleAuth(e);
      if (mounted) setState(() => _checkingSession = false);
    } on GatewayBlockedException catch (e) {
      await _handleBlockedByAdmin(e.reason, serverMessage: e.serverMessage);
      if (mounted) {
        setState(() {
          _checkingSession = false;
          _approved = true; // show home with the blocked banner
        });
      }
    } on GatewayRateLimitException catch (e) {
      // Too many requests right now, not an internet problem: keep
      // the stored session and count the wait down on the home
      // screen; starting sending waits for it to end.
      if (mounted) setState(() => _checkingSession = false);
      _handleRateLimit(e);
      if (mounted) setState(() => _approved = true);
    } catch (e) {
      // Could not confirm the session right now: keep the stored
      // session; starting sending re-checks approval first. The log
      // still says the real cause (no answer, server fault, ...).
      if (mounted) {
        setState(() {
          _checkingSession = false;
          _approved = true;
        });
      }
      _addLog(
        gatewayErrorTitleArabic(e),
        gatewayErrorMessageArabic(e),
        isError: true,
      );
    }
  }

  Future<void> _handleAuth(GatewayAuthException e) async {
    if (e.kind != GatewayAuthKind.pendingApproval) _clearRateLimit();
    _timer?.cancel();
    _timer = null;
    await NativeSmsBridge.stopForegroundService();
    if (!mounted) return;
    if (e.kind == GatewayAuthKind.pendingApproval) {
      setState(() {
        _running = false;
        _approved = false;
        _pendingApproval = true;
      });
      _addLog(
        'بانتظار سماح مدير النظام',
        gatewayAuthMessage(e.kind, serverMessage: e.serverMessage),
      );
      _startApprovalPolling();
    } else {
      // A rejected connection key is not a logout and not a block:
      // keep the stored device session, just say what happened.
      if (e.kind != GatewayAuthKind.gatewayKeyRejected) {
        await _secureStorage.delete(key: _kDeviceToken);
        _client.deviceToken = '';
      }
      if (!mounted) return;
      setState(() {
        _running = false;
        _approved = false;
        _pendingApproval = false;
        _loginError = gatewayAuthMessage(
          e.kind,
          serverMessage: e.serverMessage,
        );
      });
      _addLog(
        gatewayErrorTitleArabic(e),
        gatewayAuthMessage(e.kind, serverMessage: e.serverMessage),
        isError: true,
      );
    }
  }

  void _startApprovalPolling() {
    _approvalTimer?.cancel();
    _approvalTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _checkApproval(),
    );
  }

  Future<void> _checkApproval() async {
    if (_rateLimitSeconds > 0) return; // wait out the rate limit
    try {
      final registration = await _client.registerDevice(
        deviceName: _deviceName,
        sims: _sims,
      );
      await _storeToken(registration.deviceToken);
      if (!mounted) return;
      _applyRegistration(registration);
      if (registration.isApproved) {
        _approvalTimer?.cancel();
        setState(() {
          _approved = true;
          _pendingApproval = false;
        });
        _addLog(
          'تمت الموافقة على هذا الجهاز',
          'يمكنك الآن الضغط على «بدء الإرسال».',
        );
      }
    } on GatewayRateLimitException catch (e) {
      // Pause approval checks until the wait ends; the countdown
      // on screen says how long, then checking resumes by itself.
      _handleRateLimit(e);
    } on GatewayAuthException catch (e) {
      if (e.kind == GatewayAuthKind.pendingApproval) {
        // Still waiting; the next check runs on its own.
      } else {
        _approvalTimer?.cancel();
        await _handleAuth(e);
      }
    } on GatewayBlockedException catch (e) {
      _approvalTimer?.cancel();
      await _handleBlockedByAdmin(e.reason, serverMessage: e.serverMessage);
      if (mounted) setState(() => _approved = true);
    } catch (e) {
      // Still waiting; the next check runs on its own. The log says
      // the real cause once (identical entries only refresh time).
      _addLog(
        gatewayErrorTitleArabic(e),
        gatewayErrorMessageArabic(e),
        isError: true,
      );
    }
  }

  static String _normaliseUsername(String value) => value.trim().toLowerCase();

  /// True while the account currently typed is the stopped one and
  /// its wait has not ended yet.
  bool get _loginStoppedForCurrentAccount =>
      _loginWaitSeconds > 0 &&
      _loginWaitUsername != null &&
      _normaliseUsername(_usernameController.text) == _loginWaitUsername;

  /// Starts (or restarts) the live per-second countdown for the
  /// stopped [username]. When it reaches zero the wait clears and
  /// the login button enables itself again.
  void _startLoginWait(String username, int seconds, {String? serverMessage}) {
    _loginWaitTimer?.cancel();
    _loginWaitServerMessage = serverMessage;
    _loginWaitUsername = _normaliseUsername(username);
    _loginWaitUntil = DateTime.now().add(Duration(seconds: seconds));
    setState(() {
      _loginWaitSeconds = seconds;
      _loginError = null;
    });
    _loginWaitTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final until = _loginWaitUntil;
      final remaining = until == null
          ? 0
          : loginWaitRemainingSeconds(until, DateTime.now());
      if (remaining <= 0) {
        _loginWaitTimer?.cancel();
        _loginWaitTimer = null;
        setState(() {
          _loginWaitSeconds = 0;
          _loginWaitUsername = null;
          _loginWaitUntil = null;
          _loginWaitServerMessage = null;
        });
      } else if (remaining != _loginWaitSeconds) {
        setState(() => _loginWaitSeconds = remaining);
      }
    });
  }

  void _clearRateLimit() {
    _rateLimitTimer?.cancel();
    _rateLimitTimer = null;
    _rateLimitSeconds = 0;
    _rateLimitUntil = null;
    _rateLimitServerMessage = null;
  }

  /// Starts (or restarts) the live rate-limit countdown. Polling
  /// and approval checks pause while it runs and resume by
  /// themselves when it ends, so the user never has to guess when
  /// to retry and the phone never hammers the system meanwhile.
  void _handleRateLimit(GatewayRateLimitException e) {
    _rateLimitTimer?.cancel();
    _rateLimitUntil = DateTime.now().add(
      Duration(seconds: e.retryAfterSeconds),
    );
    if (mounted) {
      setState(() {
        _rateLimitSeconds = e.retryAfterSeconds;
        _rateLimitServerMessage = e.serverMessage;
      });
    }
    _addLog(
      'كثرة الطلبات — إيقاف مؤقت',
      '${rateLimitWaitMessageArabic(e.retryAfterSeconds, serverMessage: e.serverMessage)} '
          '${(_running || _pendingApproval) ? 'سيحاول الهاتف من جديد وحده بعد انتهاء الانتظار.' : 'اضغط «بدء الإرسال» بعد انتهاء الانتظار.'}',
      isError: true,
    );
    _rateLimitTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final until = _rateLimitUntil;
      final remaining = until == null
          ? 0
          : loginWaitRemainingSeconds(until, DateTime.now());
      if (remaining <= 0) {
        setState(_clearRateLimit);
        if (_running) {
          _pollOnce();
          _scheduleNextPoll();
        } else if (_pendingApproval) {
          _checkApproval();
        }
      } else if (remaining != _rateLimitSeconds) {
        setState(() => _rateLimitSeconds = remaining);
      }
    });
  }

  Future<void> _login() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;
    if (username.isEmpty || password.isEmpty || _loggingIn) return;
    // This account is stopped for a while; the countdown on screen
    // says for how long. A different account is not stopped.
    if (_loginStoppedForCurrentAccount) return;
    setState(() {
      _loggingIn = true;
      _loginError = null;
    });
    try {
      final registration = await _client.loginDevice(
        username: username,
        password: password,
        deviceName: _deviceName,
        sims: _sims,
      );
      _passwordController.clear(); // never keep the password
      await _storeToken(registration.deviceToken);
      if (!mounted) return;
      _applyRegistration(registration);
      setState(() {
        _approved = registration.isApproved;
        _pendingApproval = !registration.isApproved;
      });
      if (_pendingApproval) _startApprovalPolling();
    } on GatewayTooManyAttemptsException catch (e) {
      _passwordController.clear();
      if (mounted) {
        _startLoginWait(
          username,
          e.retryAfterSeconds,
          serverMessage: e.serverMessage,
        );
      }
    } on GatewayAuthException catch (e) {
      _passwordController.clear();
      if (mounted) {
        setState(
          () => _loginError = gatewayAuthMessage(
            e.kind,
            serverMessage: e.serverMessage,
          ),
        );
      }
    } on GatewayBlockedException catch (e) {
      _passwordController.clear();
      await _handleBlockedByAdmin(e.reason, serverMessage: e.serverMessage);
      if (mounted) setState(() => _approved = true);
    } catch (e) {
      // Only a request that got no answer is an internet problem;
      // a server fault or unclear answer says so plainly.
      if (mounted) {
        setState(() => _loginError = gatewayErrorMessageArabic(e));
      }
    } finally {
      if (mounted) setState(() => _loggingIn = false);
    }
  }

  Future<void> _logout() async {
    _timer?.cancel();
    _timer = null;
    _approvalTimer?.cancel();
    _loginWaitTimer?.cancel();
    _loginWaitTimer = null;
    _loginWaitSeconds = 0;
    _loginWaitUsername = null;
    _loginWaitUntil = null;
    _loginWaitServerMessage = null;
    _clearRateLimit();
    _blockedServerMessage = null;
    await NativeSmsBridge.stopForegroundService();
    await _secureStorage.delete(key: _kDeviceToken);
    _client.deviceToken = '';
    if (!mounted) return;
    setState(() {
      _running = false;
      _approved = false;
      _pendingApproval = false;
    });
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kLocalSim, _localSimSlot);
  }

  void _addLog(String title, String detail, {bool isError = false}) {
    if (!mounted) return;
    final entry = LogEntry(
      time: DateTime.now(),
      title: title,
      detail: detail,
      isError: isError,
    );
    setState(() {
      if (_logs.isNotEmpty && isSameLogEntry(_logs.first, entry)) {
        _logs[0] = entry; // same state again: refresh its time only
      } else {
        _logs.insert(0, entry);
        if (_logs.length > 60) _logs.removeLast();
      }
    });
  }

  Future<void> _requestPermissions() async {
    final ok = await NativeSmsBridge.requestPermissions();
    final sims = ok
        ? await NativeSmsBridge.getSimCards()
        : const <SimCardInfo>[];
    if (!mounted) return;
    setState(() {
      _hasPerms = ok;
      _sims = sims;
    });
    _addLog(
      ok ? 'تم منح الصلاحيات' : 'الصلاحيات ناقصة',
      ok
          ? 'تم اكتشاف ${sims.length} شريحة اتصال.'
          : 'يرجى السماح بصلاحية إرسال الرسائل وحالة الهاتف.',
      isError: !ok,
    );
  }

  /// Total stop by the system admin: stop polling and the foreground
  /// service completely, with no automatic retry. The start button
  /// returns so the user can try again after the admin unblocks the
  /// device (a deleted device registers again as a new device).
  Future<void> _handleBlockedByAdmin(
    GatewayBlockReason reason, {
    String? serverMessage,
  }) async {
    _clearRateLimit();
    _timer?.cancel();
    _timer = null;
    await NativeSmsBridge.stopForegroundService();
    if (!mounted) return;
    final deleted = reason == GatewayBlockReason.deviceDeleted;
    setState(() {
      _running = false;
      _blockedByAdmin = true;
      _deletedByAdmin = deleted;
      _blockedServerMessage = serverMessage;
    });
    _addLog(
        deleted
            ? 'حذف مدير النظام هذا الجهاز من النظام'
            : 'أوقف مدير النظام الاتصال بهذا الجهاز',
      gatewayBlockedMessageArabic(reason, serverMessage: serverMessage),
      isError: true,
    );
  }

  void _applyRegistration(DeviceRegistration registration) {
    _clearRateLimit();
    if (!mounted) return;
    setState(() {
      _remoteConfig = registration.config;
      _blockedByAdmin = false;
      _deletedByAdmin = false;
      _blockedServerMessage = null;
      if (registration.deviceName != null) {
        _displayName = registration.deviceName;
      }
    });
  }

  Future<void> _testConnection() async {
    await _saveSettings();
    setState(() => _testing = true);
    try {
      final client = _client;
      final registration = await client.registerDevice(
        deviceName: _deviceName,
        sims: _sims,
      );
      if (!mounted) return;
      _applyRegistration(registration);
      final cfg = registration.config;
      _addLog(
        'متصل بنظام يد بيد',
        cfg.lockSimSelection
            ? 'الشريحة محددة من لوحة التحكم: الشريحة ${cfg.preferredSimSlot ?? 1}'
            : 'يمكنك اختيار الشريحة من هذا الهاتف',
      );
    } on GatewayRateLimitException catch (e) {
      _handleRateLimit(e);
    } on GatewayBlockedException catch (e) {
      await _handleBlockedByAdmin(e.reason, serverMessage: e.serverMessage);
    } on GatewayAuthException catch (e) {
      await _handleAuth(e);
    } catch (e) {
      _addLog(
        gatewayErrorTitleArabic(e),
        gatewayErrorMessageArabic(e),
        isError: true,
      );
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
      _addLog('توقف الإرسال', 'لن تُرسل رسائل جديدة حتى تشغّله من جديد.');
      return;
    }

    if (_rateLimitSeconds > 0) return; // countdown on screen says when
    if (!_hasPerms) {
      await _requestPermissions();
      if (!_hasPerms) return;
    }

    await _saveSettings();
    try {
      final registration = await _client.registerDevice(
        deviceName: _deviceName,
        sims: _sims,
      );
      if (!mounted) return;
      await _storeToken(registration.deviceToken);
      _applyRegistration(registration);
      if (!registration.isApproved) {
        await _handleAuth(
          const GatewayAuthException(GatewayAuthKind.pendingApproval),
        );
        return;
      }
    } on GatewayRateLimitException catch (e) {
      _handleRateLimit(e);
      return;
    } on GatewayBlockedException catch (e) {
      await _handleBlockedByAdmin(e.reason, serverMessage: e.serverMessage);
      return;
    } on GatewayAuthException catch (e) {
      await _handleAuth(e);
      return;
    } catch (e) {
      _addLog(
        gatewayErrorTitleArabic(e),
        gatewayErrorMessageArabic(e),
        isError: true,
      );
      return;
    }
    await NativeSmsBridge.startForegroundService();
    setState(() => _running = true);
    _addLog(
        'بدأ الإرسال',
        _remoteConfig.enabled
            ? 'سيُرسل الهاتف الرسائل الجديدة تلقائياً.'
          : 'الإرسال موقوف من مدير النظام لهذا الجهاز، وسيبدأ وحده عند السماح به.',
    );

    await _pollOnce();
    _scheduleNextPoll();
  }

  void _scheduleNextPoll() {
    _timer?.cancel();
    if (!_running) return;
    // Never poll inside a rate-limit wait: the countdown timer
    // resumes polling itself the second the wait ends.
    final delay = _rateLimitSeconds > 0
        ? _rateLimitSeconds + 1
        : _remoteConfig.pollIntervalSeconds;
    _timer = Timer(Duration(seconds: delay), () async {
      await _pollOnce();
      _scheduleNextPoll();
    });
  }

  Future<void> _pollOnce() async {
    if (!_running || _pollingNow || _rateLimitSeconds > 0) return;
    _pollingNow = true;
    try {
      final client = _client;
      final result = await client.fetchPending(
        deviceName: _deviceName,
        sims: _sims,
      );

      if (mounted) {
        setState(() {
          _remoteConfig = result.config;
          _lastPollAt = DateTime.now();
          _blockedByAdmin = false;
          _deletedByAdmin = false;
          _blockedServerMessage = null;
          if (result.deviceName != null && result.deviceName!.isNotEmpty) {
            _displayName = result.deviceName;
          }
        });
      }

      // Periodic re-registration keeps this device present in the
      // system and picks up an admin rename or re-enable even while
      // sending is paused for this device.
      _pollCount++;
      if (_pollCount % 20 == 0) {
        final registration = await client.registerDevice(
          deviceName: _deviceName,
          sims: _sims,
        );
        _applyRegistration(registration);
      }

      if (!result.config.enabled || result.messages.isEmpty) {
        return;
      }

      for (var i = 0; i < result.messages.length; i++) {
        if (!_running) break;
        final msg = result.messages[i];
        final targetSlot = _effectiveSimSlot;

        // Sending from the SIM and confirming to the system are
        // different steps with different failures: a throttled or
        // refused confirmation must never mark a sent message as
        // failed, and must never trigger a second report.
        int? usedSlot;
        try {
          usedSlot = await NativeSmsBridge.sendSms(
            phone: msg.recipientPhone,
            body: msg.body,
            simSlot: targetSlot,
          );
        } catch (e) {
          if (mounted) setState(() => _failedCount++);
          _addLog(
            'تعذر إرسال رسالة إلى ${maskPhoneForLog(msg.recipientPhone)}',
            'تأكد من الشريحة والرصيد ثم حاول من جديد.',
            isError: true,
          );
          try {
            await client.reportResult(
              messageId: msg.id,
              sent: false,
              deviceName: _deviceName,
              simSlot: targetSlot,
              error: e.toString(),
            );
          } on GatewayBlockedException {
            rethrow;
          } on GatewayRateLimitException {
            rethrow;
          } on GatewayAuthException {
            rethrow;
          } catch (reportError) {
            _addLog(
              'تعذر تأكيد نتيجة رسالة للنظام',
              gatewayErrorMessageArabic(reportError),
              isError: true,
            );
          }
          continue;
        }
        if (mounted) setState(() => _sentCount++);
        try {
          await client.reportResult(
            messageId: msg.id,
            sent: true,
            deviceName: _deviceName,
            simSlot: usedSlot,
          );
          _addLog(
            'تم إرسال رسالة إلى ${maskPhoneForLog(msg.recipientPhone)}',
            'من الشريحة ${usedSlot ?? 1} — ${_purposeLabel(msg.purpose)}',
          );
        } on GatewayBlockedException {
          rethrow;
        } on GatewayRateLimitException {
          rethrow;
        } on GatewayAuthException {
          rethrow;
        } catch (e) {
          _addLog(
            'أُرسلت رسالة إلى ${maskPhoneForLog(msg.recipientPhone)} لكن تعذر تأكيدها للنظام',
            '${gatewayErrorMessageArabic(e)} إذا وصلت الرسالة مرة أخرى راجع مدير النظام.',
            isError: true,
            );
        }

        if (i < result.messages.length - 1) {
          await Future.delayed(
            Duration(milliseconds: _remoteConfig.sendDelayMs),
          );
        }
      }
    } on GatewayRateLimitException catch (e) {
      // Pause polling for the whole wait; the countdown resumes it.
      _timer?.cancel();
      _timer = null;
      _handleRateLimit(e);
    } on GatewayBlockedException catch (e) {
      await _handleBlockedByAdmin(e.reason, serverMessage: e.serverMessage);
    } on GatewayAuthException catch (e) {
      await _handleAuth(e);
    } catch (e) {
      _addLog(
        gatewayErrorTitleArabic(e),
        '${gatewayErrorMessageArabic(e)} سيحاول الهاتف من جديد تلقائياً.',
        isError: true,
      );
    } finally {
      _pollingNow = false;
    }
  }

  String _purposeLabel(String purpose) => switch (purpose) {
        'otp' || 'registration_otp' || 'forgot_password' => 'رمز تحقق',
        'gateway_test' || 'test' => 'رسالة تجريبية',
        'shipment_status' => 'تحديث حالة شحنة',
        'account_activated' => 'تفعيل حساب',
        _ => 'رسالة من النظام',
      };

  String _simLabel(int slot) {
    final match = _sims.where((s) => s.slot == slot).toList();
    if (match.isEmpty) return 'الشريحة $slot';
    final carrier = match.first.carrier.isNotEmpty
        ? match.first.carrier
        : match.first.displayName;
    return 'الشريحة $slot — $carrier';
  }

  Widget _buildLoginScreen(BuildContext context) {
    const orange = Color(0xFFF05A1A);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF3F4F6) : const Color(0xFF1F2430);
    final muted = isDark ? const Color(0xFFB6BCC7) : const Color(0xFF6B7280);
    final cardColor = isDark ? const Color(0xFF1E2128) : Colors.white;
    final borderColor = isDark
        ? const Color(0xFF333945)
        : const Color(0xFFF1E4DA);
    final filled =
        _usernameController.text.trim().isNotEmpty &&
        _passwordController.text.isNotEmpty;
    // Login stopped for this account: button stays grey and counts
    // down each second until it enables itself again.
    final loginStopped = _loginStoppedForCurrentAccount;

    InputDecoration fieldDecoration(
      String label,
      IconData icon, {
      Widget? suffix,
    }) => InputDecoration(
          labelText: label,
          prefixIcon: Icon(icon, color: orange),
          suffixIcon: suffix,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
          focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: orange, width: 1.6),
      ),
        );

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 40, 16, 28),
          children: [
            Center(
              child: Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: orange,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: const Icon(
                  Icons.sms_rounded,
                  color: Colors.white,
                  size: 38,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'يدبيد مرسل الرسائل',
                textAlign: TextAlign.center,
                style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w900,
                color: ink,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'سجّل الدخول بالحساب الذي أعطاك إياه مدير النظام لربط هذا الهاتف.',
                textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, color: muted, height: 1.6),
            ),
            const SizedBox(height: 24),
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: borderColor),
              ),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: _usernameController,
                      onChanged: (_) => setState(() {}),
                      textInputAction: TextInputAction.next,
                      decoration: fieldDecoration(
                          'اسم المستخدم',
                      Icons.person_outline_rounded,
                    ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _passwordController,
                      onChanged: (_) => setState(() {}),
                      obscureText: !_showPassword,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _login(),
                      decoration: fieldDecoration(
                        'كلمة المرور',
                        Icons.lock_outline_rounded,
                        suffix: IconButton(
                          onPressed: () =>
                              setState(() => _showPassword = !_showPassword),
                          icon: Icon(
                              _showPassword
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                          color: muted,
                        ),
                        ),
                      ),
                    ),
                    if (loginStopped) ...[
                      const SizedBox(height: 12),
                    Text(
                      loginWaitMessageArabic(
                        _loginWaitSeconds,
                        serverMessage: _loginWaitServerMessage,
                      ),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              height: 1.6,
                        color: Color(0xFFDC2626),
                      ),
                    ),
                    ] else if (_loginError != null) ...[
                      const SizedBox(height: 12),
                    Text(
                      _loginError!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                        color: Color(0xFFDC2626),
                      ),
                    ),
                    ],
                    const SizedBox(height: 18),
                    FilledButton(
                      onPressed: (filled && !_loggingIn && !loginStopped)
                          ? _login
                          : null,
                      style: FilledButton.styleFrom(
                        backgroundColor: orange,
                        foregroundColor: Colors.white,
                        disabledBackgroundColor: isDark
                            ? const Color(0xFF3A4150)
                            : const Color(0xFFE5E7EB),
                        disabledForegroundColor: muted,
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                        textStyle: const TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w800,
                      ),
                      ),
                      child: _loggingIn
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                          : loginStopped
                              ? Text(
                            'المحاولة بعد ${formatCountdownClock(_loginWaitSeconds)}',
                          )
                              : const Text('تسجيل الدخول'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWaitingScreen(BuildContext context) {
    const orange = Color(0xFFF05A1A);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF3F4F6) : const Color(0xFF1F2430);
    final muted = isDark ? const Color(0xFFB6BCC7) : const Color(0xFF6B7280);
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 40, 16, 28),
          child: Column(
            children: [
            const AppLottie(
              asset: AppLottieAssets.phoneVerification,
              size: 150,
            ),
            const SizedBox(height: 10),
              Text(
                'بانتظار سماح مدير النظام',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                  color: ink,
                ),
              ),
            const SizedBox(height: 10),
            Text(
                'تم تسجيل الدخول بنجاح. لن يرسل هذا الهاتف أي رسالة حتى يوافق مدير النظام على هذا الجهاز، وسيعمل وحده بعد الموافقة.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: muted, height: 1.7),
              ),
              if (_rateLimitSeconds > 0) ...[
                const SizedBox(height: 16),
                Text(
                  'كثرة الطلبات — إيقاف مؤقت\n${rateLimitWaitMessageArabic(_rateLimitSeconds, serverMessage: _rateLimitServerMessage)}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 13.5,
                    height: 1.6,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFDC2626),
                  ),
                ),
              ],
            const SizedBox(height: 24),
            FilledButton.icon(
                onPressed: _rateLimitSeconds > 0 ? null : _checkApproval,
              style: FilledButton.styleFrom(
                backgroundColor: orange,
                foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    vertical: 15,
                    horizontal: 28,
                  ),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                textStyle: const TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w800,
                  ),
              ),
              icon: const Icon(Icons.refresh_rounded),
                label: Text(
                  _rateLimitSeconds > 0
                      ? 'التحقق بعد ${formatCountdownClock(_rateLimitSeconds)}'
                      : 'التحقق من جديد',
                ),
            ),
            const SizedBox(height: 12),
            TextButton(
              onPressed: _logout,
                child: Text(
                  'تسجيل الخروج',
                  style: TextStyle(color: muted, fontWeight: FontWeight.w700),
                ),
              ),
            ],
            ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_checkingSession) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (!_approved) {
      return _pendingApproval
          ? _buildWaitingScreen(context)
          : _buildLoginScreen(context);
    }
    final locked = _remoteConfig.lockSimSelection;
    final activeSlot = _effectiveSimSlot;
    const orange = Color(0xFFF05A1A);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF3F4F6) : const Color(0xFF1F2430);
    final muted = isDark ? const Color(0xFFB6BCC7) : const Color(0xFF6B7280);
    final cardColor = isDark ? const Color(0xFF1E2128) : Colors.white;
    final borderColor = isDark
        ? const Color(0xFF333945)
        : const Color(0xFFF1E4DA);
    final softOrange = isDark
        ? const Color(0xFF3A2417)
        : const Color(0xFFFFEDE3);
    final plainSurface = isDark
        ? const Color(0xFF262B34)
        : const Color(0xFFFAFAFA);
    final outlineColor = isDark
        ? const Color(0xFF3A4150)
        : const Color(0xFFE5E7EB);

    Widget card({required Widget child}) => Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: cardColor,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: borderColor),
          ),
          child: child,
        );
    Widget sectionTitle(IconData icon, String text) => Row(
      children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
            color: softOrange,
            borderRadius: BorderRadius.circular(12),
          ),
            child: Icon(icon, color: orange, size: 20),
          ),
          const SizedBox(width: 10),
        Text(
          text,
              style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w800,
            color: ink,
          ),
        ),
      ],
    );

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
          children: [
            Row(
              children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                    color: orange,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: const Icon(
                    Icons.sms_rounded,
                    color: Colors.white,
                    size: 28,
                  ),
              ),
              const SizedBox(width: 12),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                      Text(
                        'يدبيد مرسل الرسائل',
                        style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w900,
                          color: ink,
                        ),
                      ),
                      Text(
                        _displayName ?? _deviceName,
                        style: TextStyle(fontSize: 13, color: muted),
                      ),
                    ],
                  ),
                ),
              IconButton(
                onPressed: _logout,
                tooltip: 'تسجيل الخروج',
                icon: const Icon(Icons.logout_rounded, color: orange),
              ),
              IconButton(
                onPressed: widget.onCycleThemeMode,
                tooltip: switch (widget.themeMode) {
                  ThemeMode.system => 'المظهر: حسب الهاتف',
                  ThemeMode.light => 'المظهر: فاتح',
                  ThemeMode.dark => 'المظهر: ليلي',
                },
                  icon: Icon(switch (widget.themeMode) {
                    ThemeMode.system => Icons.brightness_auto_rounded,
                    ThemeMode.light => Icons.light_mode_rounded,
                    ThemeMode.dark => Icons.dark_mode_rounded,
                  }, color: orange),
                ),
              ],
              ),
            const SizedBox(height: 18),
            card(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                  Row(
                    children: [
                    Expanded(
                        child: _StatTile(
                            label: 'رسالة أُرسلت',
                            value: '$_sentCount',
                          color: const Color(0xFF0D9488),
                        ),
                      ),
                    Expanded(
                        child: _StatTile(
                            label: 'لم تُرسل',
                            value: '$_failedCount',
                          color: const Color(0xFFDC2626),
                        ),
                      ),
                    Expanded(
                        child: _StatTile(
                            label: 'الشريحة الحالية',
                            value: '${activeSlot ?? '-'}',
                          color: orange,
                        ),
                      ),
                    ],
                  ),
                  if (_blockedByAdmin) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: isDark
                            ? const Color(0xFF3B1D1D)
                            : const Color(0xFFFEE2E2),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        gatewayBlockedMessageArabic(
                        _deletedByAdmin
                              ? GatewayBlockReason.deviceDeleted
                              : GatewayBlockReason.connectionBlocked,
                          serverMessage: _blockedServerMessage,
                        ),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 13,
                            height: 1.6,
                            fontWeight: FontWeight.w700,
                            color: isDark
                                ? const Color(0xFFFCA5A5)
                              : const Color(0xFF991B1B),
                        ),
                      ),
                    ),
                  ],
                  if (_rateLimitSeconds > 0) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: softOrange,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        'كثرة الطلبات — إيقاف مؤقت\n${rateLimitWaitMessageArabic(_rateLimitSeconds, serverMessage: _rateLimitServerMessage)}${_running ? ' سيحاول الهاتف وحده بعد انتهاء الانتظار.' : ''}',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.6,
                          fontWeight: FontWeight.w700,
                          color: ink,
                        ),
                      ),
                    ),
                  ],
                  if (_running && !_remoteConfig.enabled) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: softOrange,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        'أوقف مدير النظام الإرسال من هذا الجهاز مؤقتاً. التطبيق متصل وسيبدأ الإرسال وحده عند السماح به.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 13,
                            height: 1.6,
                            fontWeight: FontWeight.w700,
                          color: ink,
                        ),
                      ),
                    ),
                  ],
                  if (_running) ...[
                    const SizedBox(height: 14),
                    const Center(
                      child: AppLottie(
                        asset: AppLottieAssets.successConfirmation,
                        size: 110,
                        repeat: false,
                      ),
                    ),
                    Text(
                        _remoteConfig.enabled
                            ? 'الإرسال يعمل الآن'
                            : 'متصل — بانتظار سماح مدير النظام',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                        color: ink,
                      ),
                    ),
                  ],
                  if (!_running) ...[
                    const SizedBox(height: 18),
                    FilledButton.icon(
                      onPressed: _rateLimitSeconds > 0 ? null : _toggleGateway,
                      style: FilledButton.styleFrom(
                        backgroundColor: orange,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        textStyle: const TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(
                        _rateLimitSeconds > 0
                            ? 'بدء الإرسال بعد ${formatCountdownClock(_rateLimitSeconds)}'
                            : 'بدء الإرسال',
                      ),
                    ),
                  ],
                  if (_lastPollAt != null) ...[
                    const SizedBox(height: 10),
                    Text(
                        'آخر اتصال بالنظام ${_lastPollAt!.hour.toString().padLeft(2, '0')}:${_lastPollAt!.minute.toString().padLeft(2, '0')}',
                        textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: muted),
                    ),
                  ],
                  if (!_hasPerms || !_batteryOk) ...[
                    const SizedBox(height: 14),
                    Row(
                      children: [
                      if (!_hasPerms)
                        Expanded(
                            child: OutlinedButton.icon(
                          onPressed: _requestPermissions,
                          style: OutlinedButton.styleFrom(
                              foregroundColor: ink,
                              side: BorderSide(color: outlineColor),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                          icon: Icon(
                              _hasPerms
                                  ? Icons.verified_user_outlined
                                  : Icons.security_outlined,
                              size: 18,
                                color: orange,
                              ),
                          label: Text(
                                _hasPerms ? 'الصلاحيات جاهزة' : 'منح الصلاحيات',
                              ),
                            ),
                          ),
                        if (!_hasPerms && !_batteryOk)
                          const SizedBox(width: 10),
                      if (!_batteryOk)
                        Expanded(
                            child: OutlinedButton.icon(
                          onPressed: () async {
                                await NativeSmsBridge.requestIgnoreBatteryOptimizations();
                                await Future.delayed(
                                  const Duration(seconds: 2),
                                );
                                final ok =
                                    await NativeSmsBridge.isIgnoringBatteryOptimizations();
                            if (mounted) setState(() => _batteryOk = ok);
                          },
                          style: OutlinedButton.styleFrom(
                              foregroundColor: ink,
                              side: BorderSide(color: outlineColor),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                              icon: const Icon(
                                Icons.battery_saver_outlined,
                                size: 18,
                                color: orange,
                              ),
                          label: const Text('عمل دائم'),
                            ),
                          ),
                  ],
                    ),
                  ],
                ],
              ),
            ),
            if (!locked) ...[
              const SizedBox(height: 14),
              card(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                    sectionTitle(Icons.sim_card_outlined, 'شريحة الإرسال'),
                    const SizedBox(height: 12),
                    Text(
                      'اختر الشريحة التي تُرسل منها الرسائل.',
                      style: TextStyle(fontSize: 13, color: muted, height: 1.5),
                    ),
                    const SizedBox(height: 14),
                    Row(
                        children: [1, 2].map((slot) {
                      final selected = activeSlot == slot;
                      return Expanded(
                          child: Padding(
                        padding: EdgeInsets.only(
                              left: slot == 1 ? 6 : 0,
                              right: slot == 2 ? 6 : 0,
                            ),
                        child: InkWell(
                          onTap: locked
                              ? null
                              : () async {
                                  setState(() => _localSimSlot = slot);
                                  await _saveSettings();
                                      _addLog(
                                        'تم تغيير الشريحة',
                                        'الإرسال الآن من ${_simLabel(slot)}',
                                      );
                                },
                          borderRadius: BorderRadius.circular(14),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                  vertical: 14,
                                  horizontal: 8,
                                ),
                            decoration: BoxDecoration(
                              color: selected ? softOrange : plainSurface,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                  color: selected ? orange : outlineColor,
                                    width: selected ? 1.6 : 1,
                                  ),
                            ),
                            child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  if (selected)
                                      const Icon(
                                        Icons.check_circle,
                                        color: orange,
                                        size: 18,
                                      ),
                                  if (selected) const SizedBox(width: 6),
                                  Flexible(
                                      child: Text(
                                        _simLabel(slot),
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: selected
                                                  ? FontWeight.w800
                                                  : FontWeight.w600,
                                          color: selected ? orange : ink,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                          ),
                        ),
            ],
            const SizedBox(height: 14),
            card(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                  sectionTitle(Icons.link_rounded, 'الاتصال بالنظام'),
                  const SizedBox(height: 12),
                  Text(
                      'الهاتف مربوط بنظام يد بيد جاهزاً. امنح الصلاحيات ثم ابدأ الإرسال.',
                    style: TextStyle(fontSize: 13, color: muted, height: 1.6),
                  ),
                  const SizedBox(height: 14),
                  OutlinedButton.icon(
                    onPressed: (_testing || _rateLimitSeconds > 0)
                        ? null
                        : _testConnection,
                    style: OutlinedButton.styleFrom(
                        foregroundColor: orange,
                        side: const BorderSide(color: orange),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      textStyle: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                    icon: _testing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: orange,
                            ),
                          )
                        : const Icon(Icons.cloud_done_outlined, size: 19),
                    label: Text(
                      _testing
                          ? 'جارٍ التأكد…'
                          : _rateLimitSeconds > 0
                          ? 'التأكد بعد ${formatCountdownClock(_rateLimitSeconds)}'
                          : 'التأكد من الاتصال',
                    ),
                  ),
                ],
              ),
                  ),
            const SizedBox(height: 14),
            card(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                  sectionTitle(Icons.receipt_long_outlined, 'آخر العمليات'),
                  const SizedBox(height: 10),
                  if (_logs.isEmpty)
                    Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Column(
                        children: [
                          const AppLottie(
                            asset: AppLottieAssets.phoneVerification,
                            size: 130,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'لا توجد عمليات بعد.',
                              textAlign: TextAlign.center,
                            style: TextStyle(color: muted, fontSize: 13),
                          ),
                        ],
                      ),
                    )
                  else
                    ..._logs.map(
                      (entry) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 9),
                          child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  width: 34,
                                  height: 34,
                                  decoration: BoxDecoration(
                                      color: entry.isError
                                          ? (isDark
                                              ? const Color(0xFF3B1D1D)
                                              : const Color(0xFFFEE2E2))
                                          : (isDark
                                              ? const Color(0xFF12332E)
                                              : const Color(0xFFE6F7F3)),
                                borderRadius: BorderRadius.circular(10),
                              ),
                                  child: Icon(
                                      entry.isError
                                          ? Icons.error_outline
                                          : Icons.check_rounded,
                                      size: 18,
                                      color: entry.isError
                                          ? const Color(0xFFDC2626)
                                    : const Color(0xFF0D9488),
                              ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                    child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                  Text(
                                    entry.title,
                                          style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w700,
                                      color: ink,
                                    ),
                                  ),
                                      const SizedBox(height: 2),
                                  Text(
                                    entry.detail,
                                          style: TextStyle(
                                              fontSize: 12.5,
                                              color: muted,
                                      height: 1.45,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                                Text(
                                    '${entry.time.hour.toString().padLeft(2, '0')}:${entry.time.minute.toString().padLeft(2, '0')}',
                              style: TextStyle(fontSize: 11.5, color: muted),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _StatTile({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          value,
            style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.bold,
            color: color,
          ),
        ),
        Text(
          label,
            style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFFB6BCC7)
                : const Color(0xFF6B7280),
          ),
        ),
      ],
    );
  }
}
