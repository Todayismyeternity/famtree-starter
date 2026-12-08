import 'dart:typed_data';

import 'package:printing/printing.dart';

/// Retain the existing native-platform behavior.
Future<bool> downloadPdf(Uint8List bytes, String filename) =>
    Printing.sharePdf(bytes: bytes, filename: filename);
