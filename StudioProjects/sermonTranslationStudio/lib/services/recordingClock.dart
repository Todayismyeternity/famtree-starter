/// Library metadata only. Never used to calculate provider cost or credits.
class RecordingClock {
  RecordingClock({DateTime Function()? now, int Function()? monotonicMicros})
      : _now = now ?? DateTime.now, _micros = monotonicMicros ?? _defaultClock();
  static int Function() _defaultClock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }
  final DateTime Function() _now;
  final int Function() _micros;
  DateTime? _start;
  int? _origin;
  int? _activeSince;
  int _activeMicros = 0;
  Map<String, Object>? _final;
  bool get finalized => _final != null;

  void start() {
    if (finalized || _activeSince != null) return;
    final tick = _micros();
    _start ??= _now().toUtc();
    _origin ??= tick;
    _activeSince = tick;
  }

  void pause() => _pauseAt(_micros());

  void _pauseAt(int tick) {
    final since = _activeSince;
    if (since == null) return;
    final elapsed = tick - since;
    if (elapsed > 0) _activeMicros += elapsed;
    _activeSince = null;
  }

  /// Freeze once at End & save, before awaiting microphone/provider draining.
  /// Use elapsed monotonic time for the UTC end to avoid clock changes mid-session.
  Map<String, Object>? finish() {
    if (_final != null) return _final;
    final start = _start;
    final origin = _origin;
    if (start == null || origin == null) return null;
    final tick = _micros();
    _pauseAt(tick);
    final elapsed = tick - origin;
    if (elapsed < 0 || _activeMicros ~/ 1000000 > elapsed ~/ 1000000) return null;
    _final = Map<String, Object>.unmodifiable({
      'recording_started_at': start.toIso8601String(),
      'recording_ended_at': start.add(Duration(microseconds: elapsed)).toIso8601String(),
      'recording_duration_seconds': _activeMicros ~/ 1000000,
    });
    return _final;
  }
}
