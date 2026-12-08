import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import '../../services/channelApi.dart';
import '../../services/studioPaymentPreflight.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';

/// Localhost-only diagnostics. Reuses the same session as existing payments.
class PaymentPreflightPanel extends StatefulWidget {
  const PaymentPreflightPanel({super.key, required this.api});
  final ChannelApi api;
  @override
  State<PaymentPreflightPanel> createState() => _PaymentPreflightPanelState();
}

class _PaymentPreflightPanelState extends State<PaymentPreflightPanel> {
  http.Client? _client;
  bool _running = false;
  String? _report;
  @override
  void dispose() { _client?.close(); super.dispose(); }

  Future<void> _run() async {
    if (_running || !widget.api.isLocalFrontend || !widget.api.hasStudioSession) return;
    final email = widget.api.studioEmail;
    final api = widget.api;
    bool active() => mounted && identical(widget.api, api) && api.hasStudioSession && api.studioEmail == email;
    setState(() { _running = true; _report = null; });
    final client = http.Client();
    _client = client;
    try {
      final report = await StudioPaymentPreflight(client: client, tokenProvider: api.currentUserToken).run(isActive: active);
      if (active()) setState(() => _report = report.join('\n'));
    } catch (_) {
      if (active()) setState(() => _report = 'Preflight unavailable. Retry with an active Studio session.');
    } finally {
      if (identical(_client, client)) { _client = null; client.close(); }
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) => StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    SanctuaryEyebrow('Development · Studio payments', color: context.studioColors.mint),
    const SizedBox(height: 10),
    const Text('Read-only verification using your signed-in Studio session. No checkout or credentials required.'),
    const SizedBox(height: 10),
    FilledButton.icon(onPressed: _running ? null : _run, icon: const Icon(Icons.fact_check_outlined), label: Text(_running ? 'Checking endpoints…' : 'Verify Studio payments')),
    if (_running) const LinearProgressIndicator(),
    if (_report != null) ...[
      const SizedBox(height: 12),
      SelectableText(_report!, style: const TextStyle(fontSize: 14, height: 1.5)),
      TextButton.icon(onPressed: () async {
        await Clipboard.setData(ClipboardData(text: _report!));
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Payment verification report copied.')));
      }, icon: const Icon(Icons.copy_rounded), label: const Text('Copy report')),
    ],
  ]));
}
