import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/micBridge.dart';
import 'appTheme.dart';

/// A visual signal meter based on real browser AudioWorklet microphone samples.
/// It never draws fabricated sound when no input samples arrive.
class MicrophoneMeter extends StatefulWidget {
  const MicrophoneMeter({super.key, required this.running, this.compact = false, this.showDiagnostics = true, this.slim = false});

  final bool running;
  final bool compact;
  final bool showDiagnostics;
  final bool slim;

  @override
  State<MicrophoneMeter> createState() => _MicrophoneMeterState();
}

class _MicrophoneMeterState extends State<MicrophoneMeter> {
  static const int barCount = 24;
  static const Duration pollInterval = Duration(milliseconds: 100);

  Timer? _timer;
  bool _receivingSamples = false;
  bool _socketOpen = false;
  bool _trackMuted = false;
  double _rms = 0;
  double _peak = 0;
  int _framesSent = 0;
  int _bytesSent = 0;
  String _deviceLabel = '';
  List<double> _bars = List<double>.filled(barCount, 0);

  @override
  void initState() {
    super.initState();
    if (widget.running) _startPolling();
  }

  @override
  void didUpdateWidget(covariant MicrophoneMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running == widget.running) return;
    if (widget.running) {
      _startPolling();
    } else {
      _timer?.cancel();
      _timer = null;
      setState(_reset);
    }
  }

  void _reset() {
    _receivingSamples = false;
    _socketOpen = false;
    _trackMuted = false;
    _rms = 0;
    _peak = 0;
    _framesSent = 0;
    _bytesSent = 0;
    _deviceLabel = '';
    _bars = List<double>.filled(barCount, 0);
  }

  void _startPolling() {
    _timer?.cancel();
    _readMicLevel();
    _timer = Timer.periodic(pollInterval, (_) => _readMicLevel());
  }

  void _readMicLevel() {
    if (!mounted || !widget.running) return;
    try {
      final status = jsonDecode(MicBridge.status()) as Map<String, dynamic>;
      final measured = status['bars'] as List<dynamic>? ?? const [];
      setState(() {
        _receivingSamples = status['receivingSamples'] == true;
        _socketOpen = status['socketOpen'] == true;
        _trackMuted = status['trackMuted'] == true;
        _rms = (status['rms'] as num?)?.toDouble() ?? 0;
        _peak = (status['peak'] as num?)?.toDouble() ?? 0;
        _framesSent = (status['framesSent'] as num?)?.toInt() ?? 0;
        _bytesSent = (status['bytesSent'] as num?)?.toInt() ?? 0;
        _deviceLabel = status['deviceLabel']?.toString() ?? '';
        _bars = List<double>.generate(barCount, (i) => i < measured.length
            ? ((measured[i] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0).toDouble()
            : 0.0);
      });
    } catch (_) {
      // No fake activity if the browser bridge is missing or out of date.
      if (mounted) setState(_reset);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasInput = widget.running && _receivingSamples && !_trackMuted;
    final weakInput = hasInput && _rms < 0.004;
    final color = !hasInput ? context.studioColors.muted
        : weakInput ? context.studioColors.bronze : context.studioColors.mint;
    final state = !widget.running ? 'Microphone off'
        : _trackMuted ? 'Microphone muted'
        : !_receivingSamples ? 'Waiting for microphone samples'
        : weakInput ? 'Signal extremely low'
        : 'Microphone receiving audio';
    final transport = !widget.running ? 'No audio streaming'
        : !_socketOpen ? 'Audio WebSocket disconnected'
        : _framesSent == 0 ? 'No PCM frames transmitted'
        : 'PCM frames transmitting';

    if (widget.slim) {
      final label = !widget.running ? 'Mic off' : !_socketOpen ? 'Audio disconnected'
          : _trackMuted ? 'Mic muted' : !_receivingSamples ? 'Waiting for audio'
          : weakInput ? 'Low audio' : 'Mic active';
      return Semantics(label: label, child: Row(children: [
        Icon(Icons.mic_rounded, size: 14, color: color),
        const SizedBox(width: 5),
        Expanded(flex: 4, child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, color: color))),
        const SizedBox(width: 8),
        Expanded(flex: 5, child: SizedBox(height: 16, child: CustomPaint(
          painter: _MicSignalBarsPainter(
            bars: hasInput ? _bars : List<double>.filled(barCount, 0), color: color),
        ))),
      ]));
    }

    if (widget.compact) {
      return Semantics(
        label: widget.showDiagnostics
            ? 'Microphone status: $state. $transport. RMS ${_rms.toStringAsFixed(5)}. Frames sent $_framesSent.'
            : 'Microphone status: $state.',
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: context.studioColors.recessed,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: .30)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.mic_rounded, size: 15, color: color),
              const SizedBox(width: 7),
              Expanded(child: Text(widget.showDiagnostics ? state : !widget.running ? 'Microphone off'
                    : _trackMuted ? 'Microphone muted' : !_receivingSamples ? 'Waiting for audio'
                    : weakInput ? 'Low audio level' : 'Microphone active', maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color))),
              if (widget.showDiagnostics) Text(_rms.toStringAsFixed(3),
                style: TextStyle(fontSize: 12, color: context.studioColors.muted)),
            ]),
            const SizedBox(height: 7),
            SizedBox(
              width: double.infinity,
              height: 38,
              child: CustomPaint(painter: _MicSignalBarsPainter(
                bars: hasInput ? _bars : List<double>.filled(barCount, 0),
                color: color,
              )),
            ),
            if (widget.showDiagnostics && _deviceLabel.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(_deviceLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: context.studioColors.muted)),
            ],
            if (widget.running && !_socketOpen) ...[
              const SizedBox(height: 5),
              Text(widget.showDiagnostics ? 'Audio WebSocket disconnected' : 'Audio connection interrupted',
                style: TextStyle(fontSize: 12, color: context.studioColors.bronze)),
            ],
          ]),
        ),
      );
    }

    return Semantics(
      label: 'Microphone status: $state. $transport. '
          'RMS ${_rms.toStringAsFixed(5)}. Frames sent $_framesSent.',
      liveRegion: false,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: context.studioColors.recessed,
          border: Border.all(color: color.withOpacity(0.38)),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.graphic_eq_rounded, size: 21, color: color),
            const SizedBox(width: 9),
            Expanded(child: Text(state, style: TextStyle(
                color: color, fontWeight: FontWeight.w700, fontSize: 14))),
            Text(widget.running ? 'LIVE INPUT' : 'INPUT OFF',
                style: TextStyle(color: context.studioColors.muted, fontSize: 12)),
          ]),
          const SizedBox(height: 12),
          SizedBox(width: double.infinity, height: 64,
              child: CustomPaint(painter: _MicSignalBarsPainter(
                  bars: hasInput ? _bars : List<double>.filled(barCount, 0),
                  color: color))),
          const SizedBox(height: 10),
          Wrap(spacing: 16, runSpacing: 6, children: [
            _stat('RMS', _rms.toStringAsFixed(5)),
            _stat('Peak', _peak.toStringAsFixed(5)),
            _stat('Frames sent', '$_framesSent'),
            _stat('Data sent', '${(_bytesSent / 1024).toStringAsFixed(1)} KiB'),
          ]),
          const SizedBox(height: 8),
          Text(transport, style: TextStyle(fontSize: 12,
              color: _framesSent > 0 ? context.studioColors.mint : context.studioColors.bronze)),
          if (_deviceLabel.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('Input: $_deviceLabel', overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: context.studioColors.muted)),
          ],
          if (weakInput) ...[
            const SizedBox(height: 6),
            Text('Signal is too low for reliable speech recognition. '
                'Check the microphone device and Windows input volume.',
                style: TextStyle(fontSize: 12, color: context.studioColors.bronze)),
          ],
        ]),
      ),
    );
  }

  Widget _stat(String name, String value) => Text.rich(TextSpan(children: [
    TextSpan(text: '$name  ', style: TextStyle(color: context.studioColors.muted, fontSize: 12)),
    TextSpan(text: value, style: TextStyle(
        color: context.studioColors.text, fontWeight: FontWeight.w600, fontSize: 12)),
  ]));
}

class _MicSignalBarsPainter extends CustomPainter {
  _MicSignalBarsPainter({required this.bars, required this.color});

  final List<double> bars;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty || size.width <= 0) return;
    const gap = 3.0;
    final barWidth = (size.width - gap * (bars.length - 1)) / bars.length;
    if (barWidth <= 0) return;
    final center = size.height / 2;
    final paint = Paint()..color = color;
    for (var i = 0; i < bars.length; i++) {
      // Visual scaling exposes soft input; zero remains a flat 2-pixel bar.
      final scaled = math.pow((bars[i] / 0.04).clamp(0.0, 1.0), 0.65).toDouble();
      final height = math.max(2.0, scaled * (size.height - 4));
      canvas.drawRRect(RRect.fromRectAndRadius(
          Rect.fromLTWH(i * (barWidth + gap), center - height / 2,
              barWidth, height),
          const Radius.circular(3)), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _MicSignalBarsPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.bars != bars;
}
