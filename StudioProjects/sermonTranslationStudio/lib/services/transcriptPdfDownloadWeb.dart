// The existing Sermo Chrome target uses Dart's JavaScript web compiler.
// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:html' as html;
import 'dart:typed_data';

/// Initiates a local browser download without a Flutter platform channel.
/// A true result means the request was dispatched, not that the user saved it.
Future<bool> downloadPdf(Uint8List bytes, String filename) async {
  if (bytes.isEmpty) throw ArgumentError('PDF data is empty.');
  final body = html.document.body;
  if (body == null) throw StateError('Browser document is not ready.');
  final blob = html.Blob(<Object>[bytes], 'application/pdf');
  final url = html.Url.createObjectUrlFromBlob(blob);
  html.AnchorElement? anchor;
  try {
    anchor = html.AnchorElement(href: url)
      ..download = filename
      ..style.display = 'none';
    body.children.add(anchor);
    anchor.click();
    return true;
  } finally {
    anchor?.remove();
    // Keep the URL alive while the browser consumes the download.
    Timer(const Duration(seconds: 30), () => html.Url.revokeObjectUrl(url));
  }
}
