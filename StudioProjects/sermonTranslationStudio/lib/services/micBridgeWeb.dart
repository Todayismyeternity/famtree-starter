import 'dart:convert';
import 'dart:js_interop';
import '../config/sermoBrand.dart';

@JS('sermonMicStart')
external JSPromise<JSString> _micStart(JSString socketUrl, JSString accessToken, JSString deviceId);
@JS('sermonMicRequestInputsV2')
external JSPromise<JSString> _micInputs(JSBoolean requestAccess);
@JS('sermonMicSelectedInput')
external JSString _micSelectedInput();
@JS('sermonMicSelectInput')
external void _micSelectInput(JSString deviceId);
@JS('sermonMicStop')
external JSPromise<JSString> _micStop();
@JS('sermonMicGetStatus')
external JSString _micGetStatus();
@JS('sermonMicOpenTest')
external void _micOpenTest();
@JS('sermonMicSetSpeakerFocus')
external JSBoolean _micSetSpeakerFocus(JSBoolean enabled);

class MicBridge {
  static String selectedInput() => _micSelectedInput().toDart;
  static void selectInput(String deviceId) => _micSelectInput(deviceId.toJS);
  static String status() => _micGetStatus().toDart;
  static void openTest() => _micOpenTest();
  static bool setSpeakerFocus(bool enabled) {
    try { return _micSetSpeakerFocus(enabled.toJS).toDart; }
    catch (_) { return false; }
  }
  static Future<Map<String, String>> inputs({bool requestAccess = false}) async {
    late final JSPromise<JSString> request;
    try {
      request = _micInputs(requestAccess.toJS);
    } catch (_) {
      throw StateError('Original microphone bridge is not loaded. Fully reload ${SermoBrand.name} in Chrome.');
    }
    final raw = jsonDecode((await request.toDart).toDart) as Map<String, dynamic>;
    if (raw['ok'] != true) throw StateError(raw['error']?.toString() ?? 'Microphone discovery failed.');
    final rows = raw['devices'] as List<dynamic>;
    return {for (final row in rows) row['id'] as String: row['label'] as String};
  }
  static Future<String> start(String socketUrl, String token, {String deviceId = ''}) async =>
      (await _micStart(socketUrl.toJS, token.toJS, deviceId.toJS).toDart).toDart;
  static Future<String> stop() async => (await _micStop().toDart).toDart;
}
