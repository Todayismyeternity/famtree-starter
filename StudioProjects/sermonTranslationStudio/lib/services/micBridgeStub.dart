class MicBridge {
  static String selectedInput() => '';
  static void selectInput(String deviceId) {}
  static String status() => '{"running":false,"receivingSamples":false,"rms":0,"peak":0,"bars":[],"framesSent":0,"bytesSent":0,"socketOpen":false,"trackMuted":false,"deviceLabel":""}';
  static void openTest() => throw UnsupportedError('Microphone test requires Flutter Web.');
  static bool setSpeakerFocus(bool enabled) => false;
  static Future<Map<String, String>> inputs({bool requestAccess = false}) async => {};
  static Future<String> start(String socketUrl, String token, {String deviceId = ''}) async =>
      throw UnsupportedError('Live microphone capture is available in Flutter Web.');
  static Future<String> stop() async => 'Stopped';
}
