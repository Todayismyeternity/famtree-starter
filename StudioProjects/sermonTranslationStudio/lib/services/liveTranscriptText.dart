import '../models/channelModel.dart';

/// Formats finalized, ordered source-language captions into one running
/// transcript, followed by the current provisional phrase (if any).
///
/// The interim phrase is never persisted here: the server's segment_added
/// event supplies the authoritative final text. This makes corrections and
/// snapshots update the same field without repeated or missing words.
String composeLiveTranscript(SermonChannel? channel, String? partialText) {
  final ordered = List<TranscriptSegment>.of(channel?.segments ?? const <TranscriptSegment>[])
    ..sort((left, right) => left.sequence.compareTo(right.sequence));
  final pieces = <String>[];
  for (final segment in ordered) {
    final corrected = channel == null
        ? null
        : segment.captions[channel.sourceLanguage]?.text;
    final text = (corrected ?? segment.sourceText).trim();
    if (text.isNotEmpty) pieces.add(text);
  }
  final interim = partialText?.trim() ?? '';
  if (interim.isNotEmpty) pieces.add(interim);
  return pieces.join(' ');
}
