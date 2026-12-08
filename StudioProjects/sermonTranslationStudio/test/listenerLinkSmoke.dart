import '../lib/services/listenerLink.dart';

void check(bool result, String name) {
  if (!result) throw StateError(name);
}

void main() {
  check(listenerChannelFromUri(Uri.parse('http://localhost:50955/')) == null, 'speaker root');
  check(listenerChannelFromUri(Uri.parse('http://localhost:50955/?channel=abc#')) == 'abc', 'legacy QR');
  check(listenerChannelFromUri(Uri.parse('http://localhost:50955/#/?channel=abc')) == 'abc', 'hash route');
  check(listenerChannelFromUri(Uri.parse('https://example.com/?channel=abc')) == 'abc', 'public URL');
  check(listenerChannelFromUri(Uri.parse('https://example.com/?channel=')) == null, 'empty channel');
  check(listenerShareUri(Uri.parse('http://localhost:50955/?#'), 'abc').toString() ==
      'http://localhost:50955/?channel=abc', 'clean QR');
  check(listenerShareUri(Uri.parse('https://example.com/sub/?old=1#old'), 'a+b').toString() ==
      'https://example.com/sub/?channel=a%2Bb', 'encoding and subpath');
  print('Listener link checks passed.');
}
