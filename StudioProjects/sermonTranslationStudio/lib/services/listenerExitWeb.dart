// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:html' as html;

/// Replace the room URL so refresh cannot reopen the listener on sign-in.
bool leaveListenerUrl(Uri base) {
  html.window.location.replace(base.toString());
  return true;
}
