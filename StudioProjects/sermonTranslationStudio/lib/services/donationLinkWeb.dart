// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:html' as html;

void Function() watchDonationFocus(void Function() callback) {
  final focus = html.window.onFocus.listen((_) => callback());
  final visibility = html.document.onVisibilityChange.listen((_) {
    if (html.document.visibilityState == 'visible') callback();
  });
  return () { focus.cancel(); visibility.cancel(); };
}

/// Called directly from a user click after Studio creates the hosted session.
bool openDonationLink(Uri uri) {
  final anchor = html.AnchorElement(href: uri.toString())
    ..target = '_blank' ..rel = 'noopener noreferrer';
  anchor.click();
  return true;
}
