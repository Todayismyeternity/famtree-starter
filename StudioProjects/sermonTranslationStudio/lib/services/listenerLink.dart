/// Public listener links carry a channel key, never a speaker credential.
String? listenerChannelFromUri(Uri uri) {
  final direct = uri.queryParameters['channel']?.trim();
  if (direct != null && direct.isNotEmpty) return direct;
  // Accept older hash-route links as well as canonical query links.
  final fragment = uri.fragment;
  final queryAt = fragment.indexOf('?');
  final candidate = queryAt >= 0
      ? fragment.substring(queryAt + 1)
      : fragment.startsWith('channel=') ? fragment : '';
  if (candidate.isEmpty) return null;
  try {
    final channel = Uri.splitQueryString(candidate)['channel']?.trim();
    return channel == null || channel.isEmpty ? null : channel;
  } on FormatException {
    return null;
  }
}

/// Construct a fresh URI rather than replacing query/fragment with empty
/// strings, which would retain trailing '?' and '#' delimiters.
Uri listenerBaseUri(Uri uri) => Uri(
  scheme: uri.scheme,
  host: uri.host,
  port: uri.hasPort ? uri.port : null,
  path: uri.path.isEmpty ? '/' : uri.path,
);

Uri listenerShareUri(Uri base, String channelId) => listenerBaseUri(base)
    .replace(queryParameters: {'channel': channelId});

/// Deployment configuration, not a customer-editable field. An optional public
/// frontend URL supports LAN testing or a canonical hosted application domain.
Uri publicListenerBaseUri(Uri current, {String configured = const String.fromEnvironment('SERMON_PUBLIC_WEB_URL')}) {
  final candidate = Uri.tryParse(configured.trim());
  if (candidate != null && candidate.host.isNotEmpty && candidate.userInfo.isEmpty &&
      (candidate.scheme == 'http' || candidate.scheme == 'https')) {
    return listenerBaseUri(candidate);
  }
  return listenerBaseUri(current);
}

/// Presentation links use the same public channel, with no owner credentials.
bool isProjectionUri(Uri uri) => uri.queryParameters['mode'] == 'projection';

Uri projectionShareUri(Uri base, String channelId) => listenerBaseUri(base)
    .replace(queryParameters: {'channel': channelId, 'mode': 'projection'});
