import '../models/channelModel.dart';

String listenerCaptionText(SermonChannel channel, TranscriptSegment segment, String language) =>
  (language == channel.sourceLanguage
    ? segment.captions[language]?.text ?? segment.sourceText
    : segment.captions[language]?.text ?? '').trim();

String composeListenerTranscript(SermonChannel channel, String language) {
  final segments = List<TranscriptSegment>.of(channel.segments)
    ..sort((a, b) => a.sequence.compareTo(b.sequence));
  return segments.map((segment) => listenerCaptionText(channel, segment, language))
    .where((text) => text.isNotEmpty).join('\n\n');
}
