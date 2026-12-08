import 'package:flutter/material.dart';

import '../../models/studioRecording.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';
import '../shared/recordingMetadataPanel.dart';
import 'studioTranscriptScreen.dart';

/// Studio-backed recording list. Detail is loaded on selection by the authenticated reader.
class TranscriptsPage extends StatelessWidget {
  const TranscriptsPage({super.key, required this.recordings,
      required this.loading, required this.error, required this.hasMore,
      required this.onLoadMore, required this.onRetry, required this.onOpenRecording, this.onOpenSessionCopy, this.sessionCopies = const [],
      required this.onDeleteRecording, this.deletingKey, this.deleteEnabled = true, this.activeKeys = const {}});

  final List<StudioRecording> recordings;
  final List<StudioRecording> sessionCopies;
  final bool loading;
  final String? error;
  final bool hasMore;
  final VoidCallback onLoadMore;
  final VoidCallback onRetry;
  final ValueChanged<StudioRecording> onOpenRecording;
  final ValueChanged<StudioRecording>? onOpenSessionCopy;
  final ValueChanged<StudioRecording> onDeleteRecording;
  final String? deletingKey;
  final bool deleteEnabled;
  final Set<String> activeKeys;

  Widget deleteButton(StudioRecording recording) {
    final key = recording.channelKey;
    final busy = key != null && key == deletingKey;
    return OutlinedButton.icon(
      onPressed: deleteEnabled && key != null && !busy && !activeKeys.contains(key) ? () => onDeleteRecording(recording) : null,
      icon: busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
        : const Icon(Icons.delete_outline),
      label: Text(busy ? 'Deleting…' : 'Delete'),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SanctuaryHero(eyebrow: 'Transcript library',
        title: 'Past recordings',
        subtitle: 'Your saved recording history is loaded from IntegriByte Studio.',
        icon: Icons.auto_stories_outlined),
      const SizedBox(height: 23),
      if (sessionCopies.isNotEmpty) ...[
        SanctuaryEyebrow('Current session copies', color: context.studioColors.parchment),
        const SizedBox(height: 8),
        const InfoBanner('These copies are available in this app session only. They are not a separate permanent archive.'),
        for (final copy in sessionCopies) Padding(
          padding: const EdgeInsets.only(top: 8),
          child: StudioPanel(child: ListTile(
            title: Text(copy.title ?? 'Recording'),
            subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Original transcript · current session'), RecordingMetadataPanel(recording: copy, compact: true),
            ]),
            trailing: deleteButton(copy),
            onTap: () {
              final open = onOpenSessionCopy;
              if (open != null) {
                open(copy);
              } else {
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => StudioTranscriptScreen(recording: copy, sessionCopy: true)));
              }
            },
          )),
        ),
      ],
      const SizedBox(height: 20),
      Row(children: [
        Expanded(child: SanctuaryEyebrow('Your recordings', color: context.studioColors.parchment)),
        TextButton.icon(onPressed: loading || deletingKey != null ? null : onRetry, icon: const Icon(Icons.refresh), label: const Text('Refresh')),
      ]),
      const SizedBox(height: 12),
      if (error != null) ...[
        InfoBanner(error!, warning: true),
        const SizedBox(height: 10),
        OutlinedButton.icon(onPressed: loading || deletingKey != null ? null : onRetry,
          icon: const Icon(Icons.refresh_rounded), label: const Text('Retry Studio query')),
        const SizedBox(height: 14),
      ],
      if (recordings.isEmpty && !loading && error == null)
        StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.menu_book_outlined, color: context.studioColors.gold, size: 37),
          SizedBox(height: 13),
          Text('No saved recordings yet', style: context.sermoType.title),
          SizedBox(height: 8),
          Text('Studio has no recording history to display for this speaker.',
            style: TextStyle(color: context.studioColors.muted, height: 1.55)),
        ])),
      if (recordings.isNotEmpty) LayoutBuilder(builder: (context, constraints) {
        final cols = constraints.maxWidth < 570 ? 1 :
          (constraints.maxWidth < 860 ? 2 : 3);
        final width = (constraints.maxWidth - 15 * (cols - 1)) / cols;
        return Wrap(spacing: 15, runSpacing: 15, children: [
          for (final recording in recordings)
            SizedBox(width: width, child: Material(color: Colors.transparent,
              child: InkWell(borderRadius: BorderRadius.circular(16),
                onTap: () => onOpenRecording(recording), child: StudioPanel(
              padding: EdgeInsets.zero,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Container(height: 74, padding: const EdgeInsets.all(17),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(colors: [context.studioColors.elevated, context.studioColors.surface]),
                    borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
                  child: Align(alignment: Alignment.centerLeft,
                    child: Icon(Icons.auto_stories_rounded, color: context.studioColors.gold, size: 28))),
                Padding(padding: const EdgeInsets.all(17), child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(recording.title ?? 'Recording', maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: context.sermoType.title.copyWith(fontSize: 21)),
                    if (recording.passage != null) ...[
                      const SizedBox(height: 7),
                      Text(recording.passage!, style: TextStyle(color: context.studioColors.gold, fontSize: 14)),
                    ],
                    if (recording.status != null || recording.sourceLanguage != null) ...[
                      const SizedBox(height: 10),
                      Text([
                        if (recording.status != null) recording.status!,
                        if (recording.sourceLanguage != null) recording.sourceLanguage!,
                      ].join(' · '), style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
                    ],
                    RecordingMetadataPanel(recording: recording, compact: true),
                    if (recording.preview != null) ...[
                      const SizedBox(height: 12),
                      Text(recording.preview!, maxLines: 3, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.studioColors.parchment, fontSize: 14)),
                    ],
                    const SizedBox(height: 13),
                    FilledButton.icon(
                      onPressed: () => onOpenRecording(recording),
                      icon: const Icon(Icons.menu_book_outlined), label: const Text('Open transcript')),
                    const SizedBox(height: 8),
                    deleteButton(recording),
                  ])),
              ]))))),
        ]);
      }),
      if (loading) ...[
        const SizedBox(height: 18),
        const LinearProgressIndicator(),
      ],
      if (hasMore && !loading && error == null && deletingKey == null) ...[
        const SizedBox(height: 22),
        Center(child: OutlinedButton.icon(
          onPressed: onLoadMore, icon: const Icon(Icons.expand_more_rounded),
          label: const Text('Load more recordings'))),
      ],
    ],
  );
}
