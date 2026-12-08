import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import '../lib/services/transcriptPdf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('filename is portable and does not expose a record key', () {
    expect(TranscriptPdf.fileName('John 15:1/4'), 'Sermo - John 15_1_4.pdf');
    expect(TranscriptPdf.fileName('   '), 'Sermo - Recording.pdf');
  });

  test('exports a valid PDF for a short transcript', () async {
    final bytes = await TranscriptPdf.build(title: 'Test recording',
      content: 'A complete saved manuscript.', passage: 'John 15:1-4',
      language: 'en');
    expect(ascii.decode(bytes.take(5).toList()), '%PDF-');
    expect(latin1.decode(bytes), contains('%%EOF'));
    expect(latin1.decode(bytes), contains('/FontFile2'));
  });

  test('exports curly quotes, accents and Greek with the local font', () async {
    final bytes = await TranscriptPdf.build(title: 'L’amour — José',
      content: '“Abide in me.” C’est la grâce. ἀγάπη. Благодать.', language: 'en');
    expect(ascii.decode(bytes.take(5).toList()), '%PDF-');
    expect(latin1.decode(bytes), contains('/FontFile2'));
  });

  test('long unbroken paragraph spans multiple pages', () async {
    final content = List.filled(350, 'This is a full sentence from a long sermon manuscript.').join(' ');
    final bytes = await TranscriptPdf.build(title: 'Long sermon', content: content,
      language: 'en');
    final encoded = latin1.decode(bytes);
    expect(RegExp(r'/Type\s*/Page\b').allMatches(encoded).length, greaterThan(1));
  });

  test('rejects empty transcript', () async {
    await expectLater(TranscriptPdf.build(title: 'Empty', content: '  ',
      ), throwsArgumentError);
  });
}
