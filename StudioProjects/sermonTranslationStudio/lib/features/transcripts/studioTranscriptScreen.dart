import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/studioRecording.dart';
import '../../services/externalWorkflowClient.dart';
import '../../services/transcriptPdf.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';
import '../shared/recordingMetadataPanel.dart';
import '../../config/sermoBrand.dart';

typedef TranscriptDetailLoader = Future<StudioRecording?> Function(String channelKey);

/// With onBack, this reader is content inside the existing workspace shell.
/// Without it, standalone callers retain the original route behavior.
class StudioTranscriptScreen extends StatefulWidget {
  const StudioTranscriptScreen({super.key, required this.recording,
    this.sessionCopy = false, this.loadDetail, this.onBack});
  final StudioRecording recording;
  final bool sessionCopy;
  final TranscriptDetailLoader? loadDetail;
  final VoidCallback? onBack;

  @override
  State<StudioTranscriptScreen> createState() => _StudioTranscriptScreenState();
}

class _StudioTranscriptScreenState extends State<StudioTranscriptScreen> {
  late Future<StudioRecording?> _detail;
  bool _downloadingPdf = false;

  @override
  void initState() {
    super.initState();
    _detail = _load();
  }

  @override
  void didUpdateWidget(covariant StudioTranscriptScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.recording, widget.recording) || oldWidget.sessionCopy != widget.sessionCopy) {
      _detail = _load();
    }
  }

  Future<StudioRecording?> _load() async {
    if (widget.sessionCopy) return widget.recording;
    final key = widget.recording.channelKey;
    if (key == null) {
      throw const FreelanceRuntimeException(422,
        'Studio did not return the recording key in its history View.');
    }
    final loader = widget.loadDetail;
    if (loader == null) {
      throw const FreelanceRuntimeException(503, 'Transcript detail is not connected.');
    }
    return loader(key);
  }

  void _retry() => setState(() => _detail = _load());

  String _errorMessage(Object? error) {
    if (error is FreelanceRuntimeException) return 'HTTP ${error.statusCode}: ${error.message}';
    return 'Unable to load the transcript. Check your Studio session and try again.';
  }

  Future<void> _copy(String content) async {
    await Clipboard.setData(ClipboardData(text: content));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Transcript copied')));
  }

  Future<void> _downloadPdf({required String title, required String content,
    String? passage, String? language}) async {
    if (_downloadingPdf) return;
    setState(() => _downloadingPdf = true);
    var stage = 'generation';
    try {
      final bytes = await TranscriptPdf.build(title: title, content: content,
        passage: passage, language: language);
      if (!mounted) return;
      stage = 'download';
      final started = await TranscriptPdf.download(bytes, title);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
        started ? 'PDF download requested' : 'PDF download was not completed.')));
    } catch (error, stack) {
      // Do not log the manuscript, recording identifiers, or credentials.
      debugPrint('[sermo-pdf] stage=$stage error=${error.runtimeType}\n$stack');
      final message = error is TranscriptPdfFontException
        ? 'PDF font asset ${error.font} is unavailable. Reinstall the PDF fonts and restart ${SermoBrand.name}.'
        : stage == 'generation'
          ? 'PDF generation failed (${error.runtimeType}). See the browser console for the error stage.'
          : 'PDF generated, but the download failed (${error.runtimeType}). Check browser download permissions.';
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) setState(() => _downloadingPdf = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<StudioRecording?>(
    future: _detail,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      final detail = loading || snapshot.hasError ? null : snapshot.data;
      final content = detail?.transcript;
      final passage = detail?.passage ?? widget.recording.passage;
      final title = detail?.title ?? widget.recording.title ?? 'Recording';
      final language = detail?.sourceLanguage ?? widget.recording.sourceLanguage;
      final reader = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (widget.onBack != null) ...[
          Align(alignment: Alignment.centerLeft, child: TextButton.icon(
            onPressed: widget.onBack, icon: const Icon(Icons.arrow_back_rounded),
            label: const Text('Back to transcripts'))),
          const SizedBox(height: 12),
        ],
        SanctuaryHero(
          eyebrow: widget.sessionCopy ? 'Current session copy' : 'Studio archive',
          title: title,
          subtitle: [
            if (passage != null) passage,
            if (language != null) 'Source language: ${language == 'en' ? 'English' : language}',
            if (passage == null && language == null) 'Original-language recording',
          ].join(' · '),
          icon: Icons.menu_book_outlined,
        ),
        const SizedBox(height: 20),
        RecordingMetadataPanel(recording: detail ?? widget.recording),
        const SizedBox(height: 12),
        StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionHeading('Original transcript', subtitle: 'Read the original-language manuscript.'),
          const SizedBox(height: 12),
          Wrap(spacing: 10, runSpacing: 8, children: [
            if (!widget.sessionCopy) OutlinedButton.icon(
              onPressed: loading || _downloadingPdf ? null : _retry,
              icon: const Icon(Icons.refresh_rounded), label: const Text('Refresh transcript')),
            if (content != null) Tooltip(message: 'Copy transcript', child: FilledButton.icon(
              onPressed: () => _copy(content), icon: const Icon(Icons.copy_rounded),
              label: const Text('Copy transcript'))),
            if (content != null) OutlinedButton.icon(
              key: const Key('downloadTranscriptPdf'),
              onPressed: _downloadingPdf ? null : () => _downloadPdf(
                title: title, content: content, passage: passage, language: language),
              icon: _downloadingPdf
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.picture_as_pdf_outlined),
              label: Text(_downloadingPdf ? 'Preparing PDF...' : 'Download PDF')),
          ]),
          const SizedBox(height: 12),
          Divider(color: context.studioColors.border),
          const SizedBox(height: 16),
          if (loading) ...[
            const LinearProgressIndicator(), const SizedBox(height: 12),
            const Text('Loading saved transcript from Studio...'),
          ] else if (snapshot.hasError) ...[
            InfoBanner(_errorMessage(snapshot.error), warning: true),
            const SizedBox(height: 12),
            OutlinedButton.icon(onPressed: _retry, icon: const Icon(Icons.refresh), label: const Text('Retry transcript')),
          ] else if (content != null)
            ConstrainedBox(constraints: const BoxConstraints(minHeight: 280),
              child: Align(alignment: Alignment.topLeft,
                child: SelectableText(content, style: context.sermoType.reading)))
          else ...[
            Text(detail == null ? 'No matching recording was returned by Studio.' : 'Studio returned this recording without saved transcript text.'),
            if (!widget.sessionCopy) OutlinedButton.icon(onPressed: _retry,
              icon: const Icon(Icons.refresh), label: const Text('Retry transcript')),
          ],
        ])),
      ]);
      // The dashboard owns the single vertical scroll view; no nested scroll.
      if (widget.onBack != null) return reader;
      return Scaffold(
        appBar: AppBar(title: const Text('Transcript')),
        body: SafeArea(child: SingleChildScrollView(padding: const EdgeInsets.all(24),
          child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1060), child: reader)))),
      );
    },
  );
}
