import 'package:flutter/material.dart';
import 'recordingPreferenceStoreStub.dart'
    if (dart.library.html) 'recordingPreferenceStoreWeb.dart' as storage;

/// Local browser preferences only, shared by anonymous listeners and speakers.
class AppearancePreferences {
  AppearancePreferences._();
  static const _modeKey = 'sermonHearing.appearance.v1';
  static const _sizeKey = 'sermonHearing.readingSize.v1';
  static ThemeMode? _sessionMode;
  static double? _sessionSize;
  static const readingSizes = <double>[20, 24, 30, 36, 42];

  static ThemeMode load() => _sessionMode ?? switch (storage.readPreference(_modeKey)) {
    'dark' => ThemeMode.dark,
    'system' => ThemeMode.system,
    _ => ThemeMode.light,
  };

  static void save(ThemeMode mode) {
    _sessionMode = mode;
    storage.writePreference(_modeKey, mode.name);
  }

  static double readingSize() {
    final value = _sessionSize ?? double.tryParse(storage.readPreference(_sizeKey) ?? '');
    return readingSizes.contains(value) ? value! : 24;
  }

  static void saveReadingSize(double size) {
    if (!readingSizes.contains(size)) return;
    _sessionSize = size;
    storage.writePreference(_sizeKey, size.toString());
  }
}
