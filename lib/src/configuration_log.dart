import 'dart:convert';

import 'utils/log.dart';

/// Tracks the same typed values that won configuration resolution. Sources
/// for file values are recorded by the reader that actually supplied them.
class ConfigurationLog {
  final fileSources = <String, String>{};
  final _sources = <String, String>{};

  void selected(String key, String source) => _sources[key] = source;

  void override(String key, Object value, String source, Object previous,
      String previousSource) {
    if (jsonEncode(value) == jsonEncode(previous)) return;
    Log.current.info('$key: ${_display(key, value)} from $source overrides '
        '${_display(key, previous)} from $previousSource.');
  }

  void show(Map<String, Object?> values, Map<String, String> fallbacks) {
    Log.current.debug('Resolved configuration:');
    for (final entry in values.entries) {
      final source = _sources[entry.key] ?? fallbacks[entry.key] ?? 'default';
      Log.current.debug(
          '  ${entry.key} = ${_display(entry.key, entry.value)} ($source)');
    }
  }

  String _display(String key, Object? value) {
    if (value == null) return '<unset>';
    if (key == 'auth_token') return '[REDACTED]';
    if (key == 'url' || key == 'sentry_cli_cdn_url') {
      final uri = Uri.tryParse(value.toString());
      if (uri == null ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment) {
        return '[REDACTED URL]';
      }
    }
    return jsonEncode(value);
  }
}
