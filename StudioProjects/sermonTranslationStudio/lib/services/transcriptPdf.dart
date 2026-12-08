import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart' show PdfGoogleFonts;
import '../config/sermoBrand.dart';

import 'transcriptPdfDownloadNative.dart'
    if (dart.library.html) 'transcriptPdfDownloadWeb.dart' as pdfDownload;

class TranscriptPdfFontException implements Exception {
  const TranscriptPdfFontException(this.font);
  final String font;
}

/// Generates the original manuscript locally, using the full loaded detail row.
/// No recording keys, account details or transcript text are sent to a service.
class TranscriptPdf {
  static const fontAssetDirectory = 'assets/sermoPdfFonts';

  static Future<pw.Font> _localFont(String name) async {
    try {
      return pw.Font.ttf(await rootBundle.load('$fontAssetDirectory/$name.ttf'));
    } catch (_) {
      throw TranscriptPdfFontException(name);
    }
  }

  static String fileName(String title) {
    final safe = title.trim().replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ').replaceAll(RegExp(r'[. ]+$'), '');
    final stem = safe.isEmpty ? 'Recording' : String.fromCharCodes(safe.runes.take(100));
    return '${SermoBrand.name} - $stem.pdf';
  }

  static Future<Uint8List> build({required String title, required String content,
    String? passage, String? language, bool translated = false, pw.Font? baseFont}) async {
    if (content.trim().isEmpty) throw ArgumentError('No transcript to export.');
    final text = [title, content, passage ?? '', language ?? ''].join('\n');
    final code = (language ?? '').toLowerCase().split(RegExp('[-_]')).first;
    final runes = text.runes;
    // Always use a Unicode TrueType font, even for English. The archived
    // manuscript can contain curly quotes, accents, or non-ASCII punctuation.
    final regular = baseFont ?? await _localFont('NotoSans-Regular');
    final fallback = <pw.Font>[];
    if (baseFont == null) {
      bool inRange(int a, int b) => runes.any((r) => r >= a && r <= b);
      if (inRange(0x0900, 0x097f)) fallback.add(await _localFont('NotoSansDevanagari-Regular'));
      if (inRange(0x0600, 0x06ff) || inRange(0x0750, 0x077f) || inRange(0x08a0, 0x08ff)) {
        fallback.add(await _localFont('NotoSansArabic-Regular'));
      }
      if (inRange(0x0590, 0x05ff)) fallback.add(await _localFont('NotoSansHebrew-Regular'));
      // CJK font coverage is preserved using the existing on-demand font loader.
      // No remote font requests are needed for the common Latin-script exports.
      final hasHan = inRange(0x3400, 0x9fff) || inRange(0x20000, 0x2fa1f);
      final hasKana = inRange(0x3040, 0x30ff);
      final hasHangul = inRange(0xac00, 0xd7af) || inRange(0x1100, 0x11ff);
      if (hasKana || (hasHan && code == 'ja')) {
        fallback.add(await PdfGoogleFonts.notoSansJPRegular());
      }
      if (hasHangul || (hasHan && code == 'ko')) {
        fallback.add(await PdfGoogleFonts.notoSansKRRegular());
      }
      if (hasHan && code != 'ja' && code != 'ko' && !hasKana) {
        fallback.add(await PdfGoogleFonts.notoSansSCRegular());
      }
    }
    pw.TextStyle style(double size, {PdfColor color = PdfColors.black}) =>
      pw.TextStyle(font: regular, fontFallback: fallback, fontSize: size, color: color);
    final theme = pw.ThemeData.withFont(base: regular, bold: regular,
      italic: regular, boldItalic: regular, fontFallback: fallback);
    final doc = pw.Document(title: title, author: SermoBrand.name, theme: theme);
    doc.addPage(pw.MultiPage(
      theme: theme,
      pageFormat: PdfPageFormat.letter,
      margin: const pw.EdgeInsets.fromLTRB(48, 42, 48, 42),
      maxPages: 2000,
      header: (_) => pw.Container(
        margin: const pw.EdgeInsets.only(bottom: 20),
        padding: const pw.EdgeInsets.only(bottom: 8),
        decoration: const pw.BoxDecoration(border: pw.Border(bottom: pw.BorderSide(color: PdfColors.grey400))),
        child: pw.Text('${SermoBrand.wordmark}  |  TRANSCRIPT', style: style(10, color: PdfColors.grey700)),
      ),
      footer: (context) => pw.Container(
        alignment: pw.Alignment.centerRight,
        margin: const pw.EdgeInsets.only(top: 16),
        child: pw.Text('${SermoBrand.domain}  |  Page ${context.pageNumber} of ${context.pagesCount}', style: style(9, color: PdfColors.grey700)),
      ),
      build: (_) => [
        pw.Text(title, style: style(25), overflow: pw.TextOverflow.span),
        if (passage != null && passage.trim().isNotEmpty) ...[
          pw.SizedBox(height: 6),
          pw.Text(passage, style: style(12, color: PdfColors.grey700), overflow: pw.TextOverflow.span),
        ],
        if (language != null && language.trim().isNotEmpty) ...[
          pw.SizedBox(height: 5),
          pw.Text('${translated ? 'Translation language' : 'Source language'}: ${language == 'en' ? 'English' : language}', style: style(10, color: PdfColors.grey700)),
        ],
        pw.SizedBox(height: 20),
        pw.Text(translated ? 'Translated transcript' : 'Original transcript', style: style(15)),
        pw.SizedBox(height: 10),
        // A spanning Text widget paginates even one very long paragraph.
        // Do not truncate, summarize, or export only the visible viewport.
        pw.Text(content, style: style(12).copyWith(lineSpacing: 4), overflow: pw.TextOverflow.span),
      ],
    ));
    return doc.save();
  }

  /// Browser downloads use a local Blob; native platforms retain sharing.
  static Future<bool> download(Uint8List bytes, String title) =>
    pdfDownload.downloadPdf(bytes, fileName(title));
}
