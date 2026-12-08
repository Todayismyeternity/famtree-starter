import 'package:flutter/material.dart';

import '../../models/channelModel.dart';
import '../../services/channelApi.dart';
import '../../services/liveTranscriptText.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';

/// Read-only transcript details; does not open a microphone or speaker socket.
class TranscriptDetailScreen extends StatefulWidget {
  const TranscriptDetailScreen({super.key, required this.api, required this.recording});

  final ChannelApi api;
  final SermonChannel recording;

  @override
  State<TranscriptDetailScreen> createState() => _TranscriptDetailScreenState();
}

class _TranscriptDetailScreenState extends State<TranscriptDetailScreen> {
  late SermonChannel channel = widget.recording;
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final next = await widget.api.getChannel(widget.recording.id);
      if (mounted) setState(() { channel = next; error = null; });
    } catch (exception) {
      if (mounted) setState(() => error = 'This recording is unavailable on the test backend. $exception');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = composeLiveTranscript(channel, null);
    return Scaffold(
      appBar: AppBar(title: const Text('Transcript')),
      body: SafeArea(child: SingleChildScrollView(padding: const EdgeInsets.all(24),
        child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 860),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const SanctuaryEyebrow('Transcript details'),
            const SizedBox(height: 10),
            Text(channel.title, style: context.sermoType.display),
            const SizedBox(height: 6),
            Text('${channel.passage.isEmpty ? 'No reference' : channel.passage} · ${languageName(channel.sourceLanguage)}',
              style: TextStyle(color: context.studioColors.muted)),
            const SizedBox(height: 20),
            if (loading) const LinearProgressIndicator(),
            if (error != null) InfoBanner(error!, warning: true),
            const SizedBox(height: 14),
            StudioPanel(highlighted: true, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const SectionHeading('Original transcript', subtitle: 'Finalized words from this test session.'),
              const SizedBox(height: 18),
              SelectableText(content.isEmpty ? 'No finalized speech has been recorded yet.' : content,
                style: context.sermoType.reading),
            ])),
          ])),
        )),
      ),
    );
  }
}
