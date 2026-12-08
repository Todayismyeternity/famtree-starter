import '../models/channelModel.dart';
import 'listenerTranscriptText.dart';

/// Recent captions only, in the chosen language. Never substitute untranslated
/// speech for a translation that has not arrived yet.
String projectionCaptionText(SermonChannel channel, String language, {String? partialText}) {
  final segments = [...channel.segments]..sort((a, b) => a.sequence.compareTo(b.sequence));
  final lines = segments.map((segment) => listenerCaptionText(channel, segment, language))
      .where((text) => text.isNotEmpty).toList();
  final partial = language == channel.sourceLanguage ? (partialText ?? '').trim() : '';
  if (partial.isNotEmpty) lines.add(partial);
  return lines.skip(lines.length > 3 ? lines.length - 3 : 0).join('\n\n');
}
