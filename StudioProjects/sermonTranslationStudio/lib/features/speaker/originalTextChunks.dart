/// Splits an arbitrarily long prepared transcript into bounded API segments.
/// The UI has no document-length limit; each transport segment remains small
/// enough for the established translation and caption infrastructure.
class OriginalTextChunk {
  const OriginalTextChunk(this.text, this.remainder);
  final String text;
  final String remainder;
}

/// Return the next complete piece and the still-unsent text. Prefer paragraph,
/// sentence, or word boundaries; never cut a UTF-16 surrogate pair.
OriginalTextChunk takeOriginalTextChunk(String original,
    {int maximumCharacters = 4000}) {
  if (maximumCharacters < 2 || maximumCharacters > 6000) {
    throw ArgumentError.value(maximumCharacters, 'maximumCharacters',
        'Must be between 2 and 6000');
  }
  final remaining = original.trimLeft();
  if (remaining.isEmpty) return const OriginalTextChunk('', '');
  if (remaining.length <= maximumCharacters) {
    return OriginalTextChunk(remaining.trimRight(), '');
  }

  var end = maximumCharacters;
  final minimumPreferred = (maximumCharacters * 0.6).floor();
  int? wordBreak;
  int? sentenceBreak;
  int? paragraphBreak;
  for (var i = end - 1; i >= minimumPreferred; i--) {
    final unit = remaining.codeUnitAt(i);
    if (unit == 10 || unit == 13) {
      paragraphBreak ??= i;
    }
    if (unit == 32 || unit == 9 || unit == 10 || unit == 13) {
      wordBreak ??= i;
    }
    if ((unit == 46 || unit == 33 || unit == 63) &&
        i + 1 < remaining.length) {
      final after = remaining.codeUnitAt(i + 1);
      if (after == 32 || after == 10 || after == 13) {
        sentenceBreak ??= i + 1;
      }
    }
  }
  end = paragraphBreak ?? sentenceBreak ?? wordBreak ?? end;
  // Avoid splitting a supplementary Unicode code point at a hard boundary.
  if (end < remaining.length) {
    final previous = remaining.codeUnitAt(end - 1);
    if (previous >= 0xD800 && previous <= 0xDBFF) end--;
  }
  final current = remaining.substring(0, end).trimRight();
  final leftover = remaining.substring(end).trimLeft();
  if (current.isEmpty) {
    throw StateError('Unable to split original transcript text');
  }
  return OriginalTextChunk(current, leftover);
}
