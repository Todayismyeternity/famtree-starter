import 'package:flutter_test/flutter_test.dart';
import '../lib/services/recordingClock.dart';

void main() {
  test('setup, pause and finalization are excluded; retries reuse the frozen intent', () {
    var micros = 0;
    final start = DateTime.utc(2026, 12, 8, 16);
    final clock = RecordingClock(now: () => start, monotonicMicros: () => micros);
    expect(clock.finish(), isNull);
    clock.start();
    micros += 30 * 1000000;
    clock.pause();
    micros += 30 * 1000000;
    clock.start();
    micros += 30 * 1000000;
    final result = clock.finish();
    expect(result, {'recording_started_at': start.toIso8601String(),
      'recording_ended_at': start.add(const Duration(seconds: 90)).toIso8601String(),
      'recording_duration_seconds': 60});
    micros += 20 * 1000000;
    clock.start();
    expect(identical(result, clock.finish()), isTrue);
  });
  test('partial seconds are accumulated before flooring; double controls are idempotent', () {
    var micros = 0;
    final clock = RecordingClock(now: () => DateTime.utc(2026, 12, 8), monotonicMicros: () => micros);
    clock.start();
    micros += 700000;
    clock.start();
    clock.pause();
    micros += 5000000;
    clock.pause();
    clock.start();
    micros += 700000;
    expect(clock.finish()!['recording_duration_seconds'], 1);
  });
}
