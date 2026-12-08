import '../lib/services/listenerLink.dart';
import '../lib/config/sermoBrand.dart';

void check(bool condition, String name) {
  if (!condition) throw StateError(name);
}

void main() {
  final local = Uri.parse('http://localhost:50955/?old=1#old');
  final hosted = Uri.parse('https://sermonhear.ing/?old=1#old');
  check(listenerShareUri(publicListenerBaseUri(local, configured: ''), 'abc').toString() ==
      'http://localhost:50955/?channel=abc', 'local origin fallback');
  check(listenerShareUri(publicListenerBaseUri(hosted, configured: ''), 'abc').toString() ==
      'https://sermonhear.ing/?channel=abc', 'hosted path and origin');
  final configured = publicListenerBaseUri(local, configured: 'http://192.168.1.10:50955/');
  check(listenerShareUri(configured, 'a+b').toString() ==
      'http://192.168.1.10:50955/?channel=a%2Bb', 'LAN override and encoding');
  check(publicListenerBaseUri(local, configured: 'ftp://example.com') == listenerBaseUri(local), 'invalid scheme fallback');
  check(publicListenerBaseUri(local, configured: 'https://user:pass@example.com') == listenerBaseUri(local), 'credentialed URL fallback');
  check(publicListenerBaseUri(local, configured: 'not a URL') == listenerBaseUri(local), 'invalid URL fallback');
  check(listenerChannelFromUri(listenerShareUri(configured, 'a+b')) == 'a+b', 'listener route round trip');
  check(listenerShareUri(publicListenerBaseUri(local, configured: SermoBrand.publicUrl), 'abc').toString() ==
      'https://sermonhear.ing/?channel=abc', 'canonical production link');
  print('Public listener link checks passed.');
}
