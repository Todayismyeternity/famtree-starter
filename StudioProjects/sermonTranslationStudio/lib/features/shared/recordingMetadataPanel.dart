import 'package:flutter/material.dart';
import '../../models/studioRecording.dart';
import '../../widgets/appTheme.dart';

class RecordingMetadataPanel extends StatelessWidget {
  const RecordingMetadataPanel({super.key, required this.recording, this.compact = false});
  final StudioRecording recording;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final local = MaterialLocalizations.of(context);
    String dateTime(DateTime value) {
      final date = value.toLocal();
      return '${local.formatMediumDate(date)} · ${local.formatTimeOfDay(TimeOfDay.fromDateTime(date), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
    }
    final started = recording.recordingStartedAt;
    final ended = recording.recordingEndedAt;
    final created = DateTime.tryParse(recording.createdAt ?? '');
    final seconds = recording.recordingDurationSeconds;
    String duration(int value) => [if (value >= 3600) '${value ~/ 3600} h',
      if (value >= 60) '${value ~/ 60 % 60} min', '${value % 60} sec'].join(' ');
    final rows = <String, String>{
      if (recording.speaker != null) 'Speaker': recording.speaker!,
      if (recording.series != null) 'Series': recording.series!,
      if (recording.categoryLabel != null) 'Category': recording.categoryLabel!,
      if (recording.church != null) 'Church': recording.church!,
      if (recording.location != null) 'Location': recording.location!,
      if (started != null) 'Started': dateTime(started) else if (created != null) 'Created': dateTime(created),
      if (ended != null) 'Ended': dateTime(ended),
      if (seconds != null) 'Active recording time': duration(seconds),
    };
    if (rows.isEmpty && recording.description == null) return const SizedBox.shrink();
    return Padding(padding: const EdgeInsets.only(top: 8), child: Column(
      crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final row in rows.entries) Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(
          '${row.key}: ${row.value}', style: TextStyle(color: context.studioColors.parchment, fontSize: 16, height: 1.35))),
        if (recording.description != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(
          recording.description!, maxLines: compact ? 2 : null, overflow: compact ? TextOverflow.ellipsis : null,
          style: TextStyle(color: context.studioColors.muted, fontSize: 16, height: 1.5))),
        if (recording.sessionTimingOnly) const Padding(padding: EdgeInsets.only(top: 4),
          child: Text('Some timing details are available for this session only.')),
      ],
    ));
  }
}
