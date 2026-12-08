// Browser storage is optional; private browsing or policy can block it.
import 'dart:html' as html;

String? readPreference(String key) {
  try { return html.window.localStorage[key]; } catch (_) { return null; }
}

bool writePreference(String key, String value) {
  try { html.window.localStorage[key] = value; return true; } catch (_) { return false; }
}
