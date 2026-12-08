// The public presentation tab does not receive speaker credentials.
import 'dart:js_interop';
import 'package:web/web.dart' as web;

bool openProjection(Uri uri) {
  try {
    final anchor = web.HTMLAnchorElement()
      ..href = uri.toString()
      ..target = '_blank'
      ..rel = 'noopener noreferrer';
    anchor.click();
    return true;
  } catch (_) {
    return false;
  }
}

Future<void> enterProjectionFullscreen() async {
  try {
    final element = web.document.documentElement;
    if (element == null) return;
    await element.requestFullscreen().toDart;
  } catch (_) {
    // Browser F11 remains available where supported.
  }
}

Future<void> exitProjectionFullscreen() async {
  try {
    if (web.document.fullscreenElement == null) return;
    await web.document.exitFullscreen().toDart;
  } catch (_) {
    // Fullscreen may already have been exited by the browser.
  }
}
