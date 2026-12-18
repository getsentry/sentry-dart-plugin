import 'dart:async';
import 'dart:io';

enum _Level { error, warn, normal, info, debug, trace }

/// One reporter per plugin invocation, including its asynchronous subprocesses.
class Log {
  Log({StringSink? output, StringSink? diagnostics})
      : _output = output ?? stdout,
        _diagnostics = diagnostics ?? stderr;

  final StringSink _output;
  final StringSink _diagnostics;
  _Level _level = _Level.normal;
  int warnings = 0;
  int failedUploads = 0;
  List<void Function()>? _startup;
  String? _token;

  static Log get current => Zone.current[Log] as Log? ?? Log();
  bool get verbose => _level.index >= _Level.debug.index;
  bool get interactive =>
      !Platform.environment.containsKey('CI') &&
      _output is Stdout &&
      (_output as Stdout).hasTerminal;

  Future<T> run<T>(Future<T> Function() action) {
    _startup = [];
    return runZoned(() async {
      try {
        return await action();
      } finally {
        flushStartup();
      }
    }, zoneValues: {Log: this});
  }

  /// Emits messages held back until the level was known, at the current
  /// level. Call before reporting a failure that aborts configuration.
  void flushStartup() {
    final startup = _startup;
    _startup = null;
    startup?.forEach((emit) => emit());
  }

  void configure(String? level, String? token) {
    _token = token;
    // sentry-cli also accepts mixed case and the legacy Rust filter "off".
    final name = level?.toLowerCase();
    final levels = _Level.values.where((v) =>
        v != _Level.normal && v.name == (name == 'off' ? 'error' : name));
    if (level != null && levels.isEmpty) {
      // Keep held messages; the caller flushes them at the default level.
      throw ExitError(
          2, 'Invalid log_level. Use error, warn, info, debug, or trace.');
    }
    _level = levels.isEmpty ? _Level.normal : levels.first;
    flushStartup();
  }

  static final _authorization = RegExp(
      r'(\b(?:(?:proxy-)?authorization|cookie|set-cookie):\s*).*',
      caseSensitive: false);
  static final _tokenArgument =
      RegExp(r'''(--auth-token(?:["']?\s+|=)["']?)[^\s"']+''');
  static final _control =
      RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]|[\x00-\x08\x0b-\x1f\x7f]');

  static final _httpUrl =
      RegExp(r'''https?://[^\s"<>]+''', caseSensitive: false);
  static final _requestQuery = RegExp(r'(\b[A-Z]+ /[^\s?]*)\?\S+( HTTP/\d)');

  String sanitize(String text) {
    var value = text
        .replaceAll(_control, '')
        .replaceAllMapped(_httpUrl, (match) {
          final url = match[0]!;
          if (!url.contains('@') && !url.contains('?') && !url.contains('#')) {
            return url;
          }
          final uri = Uri.tryParse(url);
          if (uri == null || uri.host.isEmpty) return '[REDACTED URL]';
          return '${uri.origin}${uri.path}';
        })
        .replaceAllMapped(_requestQuery, (m) => '${m[1]}?[REDACTED]${m[2]}')
        .replaceAllMapped(_authorization, (m) => '${m[1]}[REDACTED]')
        .replaceAllMapped(_tokenArgument, (m) => '${m[1]}[REDACTED]');
    final token = _token;
    if (token != null && token.isNotEmpty) {
      value = value.replaceAll(
          token.length >= 8
              ? token
              : RegExp(
                  '(?<![a-zA-Z0-9_])${RegExp.escape(token)}(?![a-zA-Z0-9_])'),
          '[REDACTED]');
    }
    return value;
  }

  void _line(_Level level, String text,
      {String label = '', bool always = false}) {
    if (_startup != null && level != _Level.error) {
      _startup!.add(() => _line(level, text, label: label, always: always));
      return;
    }
    // Results stay visible at every level, so even a quiet run shows what
    // reached Sentry.
    if (!always && level != _Level.normal && level.index > _level.index) {
      return;
    }
    final sink = level.index <= _Level.warn.index ? _diagnostics : _output;
    final color = sink is Stdout &&
        sink.supportsAnsiEscapes &&
        sink.hasTerminal &&
        !Platform.environment.containsKey('CI') &&
        !Platform.environment.containsKey('NO_COLOR');
    final prefix = color && label.isNotEmpty
        ? '\x1b[${level == _Level.error ? 31 : 33}m$label\x1b[0m'
        : label;
    sink.writeln('$prefix${sanitize(text)}');
  }

  void debug(String text) => _line(_Level.debug, text);
  void info(String text) => _line(_Level.info, text);
  void result(String text) => _line(_Level.normal, text);
  void warn(String text) {
    warnings++;
    _line(_Level.warn, text, label: 'Warning: ');
  }

  /// A warning shown at every log level, so users who silenced warnings still
  /// see what v4 changes. Use only for v4 notices.
  void warnAlways(String text) {
    warnings++;
    _line(_Level.warn, text, label: 'Warning: ', always: true);
  }

  void error(String text) => _line(_Level.error, text, label: 'Error: ');

  void debugHint() {
    if (!verbose) {
      _line(_Level.error,
          'For more detail, set SENTRY_LOG_LEVEL=debug and rerun the same command.');
    }
  }

  String get outcome {
    final notes = [
      if (failedUploads > 0)
        '$failedUploads failed upload${failedUploads == 1 ? '' : 's'}',
      if (warnings > 0) '$warnings warning${warnings == 1 ? '' : 's'}',
    ];
    return notes.isEmpty ? '' : ' with ${notes.join(' and ')}';
  }
}

class ExitError implements Exception {
  final int code;
  final String message;
  ExitError(this.code, this.message);

  @override
  String toString() => message;
}
