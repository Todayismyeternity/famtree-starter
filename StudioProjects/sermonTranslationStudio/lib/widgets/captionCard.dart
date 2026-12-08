import 'package:flutter/material.dart';

import '../models/channelModel.dart';
import 'appTheme.dart';

class CaptionCard extends StatelessWidget {
  const CaptionCard({super.key, required this.segment, required this.language, this.onEdit});
  final TranscriptSegment segment;
  final String language;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final caption = segment.captions[language];
    final revised = caption?.wasRevised ?? false;
    final previousText = revised && caption!.history.isNotEmpty ? caption.history.first.text : null;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: revised ? context.studioColors.gold.withValues(alpha: .09) : context.studioColors.recessed,
        border: Border.all(color: revised ? context.studioColors.goldLeaf.withValues(alpha: .66) : context.studioColors.goldLeaf.withValues(alpha: .17)),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Text('SEGMENT ${segment.sequence.toString().padLeft(2, '0')}', style: TextStyle(color: context.studioColors.muted, fontSize: 14, fontWeight: FontWeight.bold, letterSpacing: 1)),
            const Spacer(),
            if (revised) ...[
              Icon(Icons.auto_fix_high_rounded, size: 14, color: context.studioColors.yellow),
              const SizedBox(width: 5),
              Text('CORRECTED · v${caption?.version}', style: TextStyle(color: context.studioColors.yellow, fontSize: 14, fontWeight: FontWeight.bold)),
            ] else Text('LIVE TRANSCRIPT', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
          ]),
          const SizedBox(height: 12),
          if (previousText != null) ...[
            Text(previousText, style: TextStyle(color: context.studioColors.muted, fontSize: 14, decoration: TextDecoration.lineThrough, decorationColor: context.studioColors.yellow)),
            const SizedBox(height: 8),
          ],
          Text(caption?.text ?? 'Translation not yet available in this language.',
            style: context.sermoType.reading.copyWith(color: caption == null ? context.studioColors.muted : revised ? context.studioColors.gold : context.studioColors.text, fontSize: 23, fontWeight: revised ? FontWeight.w600 : FontWeight.w400)),
          const SizedBox(height: 12),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            title: Text('Original sermon text', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
            children: [Align(alignment: Alignment.centerLeft, child: Text(segment.sourceText, style: TextStyle(color: context.studioColors.muted, height: 1.4)))],
          ),
          if (revised || onEdit != null) ...[
            const SizedBox(height: 5),
            Row(children: [
      if (revised && caption != null) TextButton.icon(
      onPressed: () => showCaptionHistory(context, caption),
      icon: const Icon(Icons.history_rounded, size: 17),
      label: const Text('View revisions'),
              ),
              const Spacer(),
              if (onEdit != null && caption != null) TextButton.icon(
                onPressed: onEdit,
                icon: const Icon(Icons.edit_outlined, size: 17),
                label: const Text('Revise'),
              ),
            ]),
          ],
        ]),
      ),
    );
  }
}

void showCaptionHistory(BuildContext context, TranslatedCaption caption) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: context.studioColors.surface,
    builder: (context) => SafeArea(child: Padding(
      padding: const EdgeInsets.fromLTRB(22, 10, 22, 30),
      child: ConstrainedBox(constraints: const BoxConstraints(maxHeight: 430), child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Correction history', style: context.sermoType.title),
          const SizedBox(height: 5),
          Text('Every version is retained. Corrections never overwrite the original.', style: TextStyle(color: context.studioColors.muted)),
          const SizedBox(height: 17),
          Flexible(child: ListView.separated(
            shrinkWrap: true,
            itemCount: caption.history.length,
            separatorBuilder: (_, _) => Divider(color: context.studioColors.border),
            itemBuilder: (context, index) {
              final version = caption.history[caption.history.length - index - 1];
              return ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(version.text, style: const TextStyle(height: 1.4)),
                subtitle: Text('Version ${version.version} · ${version.reason}', style: TextStyle(color: context.studioColors.muted)),
                leading: CircleAvatar(backgroundColor: context.studioColors.elevated, child: Text('${version.version}', style: TextStyle(color: context.studioColors.mint))),
              );
            },
          )),
        ],
      )),
    )),
  );
}
