/// Persisted sending intent + background status, shared between the UI
/// isolate and the headless background isolate through
/// SharedPreferences. Once the user presses «بدء الإرسال» the intent
/// stays on forever (until logout): leaving the app, killing it, or
/// rebooting the phone must never require pressing start again.
const String kSendingEnabled = 'sms_gw_sending_enabled';
const String kSendingStatus = 'sms_gw_sending_status';
const String kSentCount = 'sms_gw_sent_count';
const String kFailedCount = 'sms_gw_failed_count';
const String kLastPollAtMs = 'sms_gw_last_poll_at_ms';
const String kLocalSimSlot = 'sms_gw_local_sim';

/// Battery-friendly poll delay.
///
/// A busy queue polls at the server-configured interval so OTPs stay
/// fast. An empty queue backs off 15s -> 30s -> 60s and stays there,
/// so an idle phone wakes the radio at most once a minute instead of
/// every few seconds. Errors back off further (30s doubling to a
/// 5-minute cap) so a dead network or server fault cannot drain the
/// battery with a tight retry loop.
Duration nextPollDelay({
  required int baseSeconds,
  required int emptyStreak,
  required bool hadMessages,
  required int errorStreak,
}) {
  final base = baseSeconds.clamp(3, 60);
  if (errorStreak > 0) {
    final seconds = 30 << (errorStreak - 1).clamp(0, 4);
    return Duration(seconds: seconds.clamp(30, 300));
  }
  if (hadMessages) return Duration(seconds: base);
  final idle = switch (emptyStreak) {
    <= 0 => base,
    1 => 15,
    2 => 30,
    _ => 60,
  };
  return Duration(seconds: idle < base ? base : idle);
}
