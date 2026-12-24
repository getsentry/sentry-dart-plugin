import 'config_keys.dart';
import 'utils/log.dart';

const _define = '--sentry-define';

/// The plugin's command line, parsed before any configuration is read.
class CliArguments {
  CliArguments._(
      {this.help = false, this.version = false, Map<String, String>? defines})
      : defines = defines ?? const {};

  /// `--help` or `-h` was passed. It takes precedence over everything else.
  final bool help;

  /// `--version` was passed.
  final bool version;

  /// `--sentry-define=<key>=<value>` values by key; a later define wins.
  final Map<String, String> defines;

  /// Throws [ExitError] with code 2 for an argument the plugin can't use. The
  /// message never repeats the argument: it may hold a token, and redaction
  /// isn't configured yet.
  /// Unknown define keys are accepted here; [ConfigurationValues] warns.
  static CliArguments parse(List<String> arguments) {
    if (arguments.any((a) => a == '--help' || a == '-h')) {
      return CliArguments._(help: true);
    }
    if (arguments.contains('--version')) return CliArguments._(version: true);

    final defines = <String, String>{};
    for (final argument in arguments) {
      if (argument != _define && !argument.startsWith('$_define=')) {
        throw ExitError(2, 'Unknown argument. Run with --help for usage.');
      }
      final definition =
          argument == _define ? '' : argument.substring(_define.length + 1);
      final separator = definition.indexOf('=');
      if (separator <= 0) {
        throw ExitError(
            2,
            'Invalid argument. Use $_define=<key>=<value>, '
            'joined with = instead of a space.');
      }
      defines[definition.substring(0, separator)] =
          definition.substring(separator + 1);
    }
    return CliArguments._(defines: defines);
  }

  static String get usage {
    final keys = configKeys
        .map((key) =>
            '  $key${boolConfigKeys.contains(key) ? '=<true|false>' : ''}')
        .join('\n');
    final deprecated = deprecatedConfigKeys.entries
        .map((e) => '  ${e.key} (use ${e.value})')
        .join('\n');
    return '''
Uploads debug symbols, source maps and ProGuard mappings to Sentry, and creates the release.

Usage: dart run sentry_dart_plugin [$_define=<key>=<value> ...]

Options:
  -h, --help                           Show this help.
      --version                        Show the plugin version.
      $_define=<key>=<value>    Set a configuration value. Overrides the
                                       pubspec.yaml sentry: block and
                                       sentry.properties.

Configuration keys:
$keys

Deprecated keys, still accepted:
$deprecated

Documentation: https://docs.sentry.io/platforms/dart/guides/flutter/debug-symbols/
''';
  }
}
