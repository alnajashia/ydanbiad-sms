import 'package:flutter_test/flutter_test.dart';
import 'package:ydan_biad_sms_sender/services/sending_state.dart';

void main() {
  group('nextPollDelay battery backoff', () {
    test('busy queue polls at the configured interval', () {
      expect(
        nextPollDelay(
          baseSeconds: 5,
          emptyStreak: 0,
          hadMessages: true,
          errorStreak: 0,
        ),
        const Duration(seconds: 5),
      );
    });

    test('empty queue backs off to one poll a minute', () {
      Duration idle(int streak) => nextPollDelay(
            baseSeconds: 5,
            emptyStreak: streak,
            hadMessages: false,
            errorStreak: 0,
          );
      expect(idle(1), const Duration(seconds: 15));
      expect(idle(2), const Duration(seconds: 30));
      expect(idle(3), const Duration(seconds: 60));
      expect(idle(100), const Duration(seconds: 60));
    });

    test('errors back off to a five-minute cap, never a tight loop', () {
      Duration err(int streak) => nextPollDelay(
            baseSeconds: 5,
            emptyStreak: 0,
            hadMessages: false,
            errorStreak: streak,
          );
      expect(err(1), const Duration(seconds: 30));
      expect(err(2), const Duration(seconds: 60));
      expect(err(3), const Duration(seconds: 120));
      expect(err(4), const Duration(seconds: 240));
      expect(err(5), const Duration(seconds: 300));
      expect(err(50), const Duration(seconds: 300));
    });
  });
}
