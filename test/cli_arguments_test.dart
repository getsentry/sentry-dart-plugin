import 'dart:io';

import 'package:sentry_dart_plugin/src/cli_arguments.dart';
import 'package:sentry_dart_plugin/src/config_keys.dart';
import 'package:sentry_dart_plugin/src/configuration_values.dart';
import 'package:sentry_dart_plugin/src/utils/config-reader/config_reader.dart';
import 'package:sentry_dart_plugin/src/utils/log.dart';
import 'package:sentry_dart_plugin/src/version.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

Matcher _exitError(Object message) => throwsA(isA<ExitError>()
    .having((e) => e.code, 'code', 2)
    .having((e) => e.message, 'message', message));

void main() {
  group('parse', () {
    test('accepts no arguments', () {
      final sut = CliArguments.parse([]);
      expect(sut.help, isFalse);
      expect(sut.version, isFalse);
      expect(sut.defines, isEmpty);
    });

    for (final flag in ['--help', '-h']) {
      test('$flag wins over every other argument, valid or not', () {
        expect(CliArguments.parse([flag]).help, isTrue);
        expect(CliArguments.parse(['--bogus', '--sentry-define=x', flag]).help,
            isTrue);
        expect(CliArguments.parse(['--version', flag]).help, isTrue);
      });
    }

    test('--version wins over invalid arguments', () {
      final sut = CliArguments.parse(['--bogus', '--version']);
      expect(sut.version, isTrue);
      expect(sut.help, isFalse);
    });

    test('reads defines, keeping = in values and empty values', () {
      final sut = CliArguments.parse([
        '--sentry-define=release=a=b',
        '--sentry-define=project=',
        '--sentry-define=org=first',
        '--sentry-define=org=second',
      ]);
      expect(sut.defines, {'release': 'a=b', 'project': '', 'org': 'second'});
    });

    test('keeps unknown define keys for the caller to warn about', () {
      expect(
          CliArguments.parse(['--sentry-define=upload_sourcemaps=true'])
              .defines,
          {'upload_sourcemaps': 'true'});
    });

    test('rejects a define without a value', () {
      expect(
          () => CliArguments.parse(['--sentry-define=upload_sourcemaps']),
          _exitError("Invalid argument '--sentry-define=upload_sourcemaps'. "
              'Use --sentry-define=<key>=<value>, for example '
              '--sentry-define=upload_source_maps=true.'));
      expect(() => CliArguments.parse(['--sentry-define=project']),
          _exitError(contains('for example --sentry-define=project=<value>.')));
    });

    test('rejects a define without a key', () {
      for (final argument in ['--sentry-define=', '--sentry-define==x']) {
        expect(() => CliArguments.parse([argument]),
            _exitError(startsWith("Invalid argument '$argument'.")));
      }
    });

    test('rejects the space-separated define form', () {
      expect(
          () => CliArguments.parse(['--sentry-define', 'org=o']),
          _exitError("Invalid argument '--sentry-define'. "
              'Use --sentry-define=<key>=<value>, joined with = instead of '
              'a space.'));
    });

    test('rejects unknown flags with a suggestion', () {
      expect(
          () => CliArguments.parse(['--sentry-defines=org=o']),
          _exitError("Unknown argument '--sentry-defines=org=o'. "
              "Did you mean '--sentry-define'? Run with --help for usage."));
      expect(
          () => CliArguments.parse(['--verison']),
          _exitError("Unknown argument '--verison'. "
              "Did you mean '--version'? Run with --help for usage."));
    });

    test('rejects unknown flags and positional arguments', () {
      expect(() => CliArguments.parse(['--zzz']),
          _exitError("Unknown argument '--zzz'. Run with --help for usage."));
      expect(() => CliArguments.parse(['upload']),
          _exitError("Unknown argument 'upload'. Run with --help for usage."));
    });
  });

  group('fromDefines', () {
    test('rejects boolean values other than true and false', () {
      expect(
          () => ConfigurationValues.fromDefines({'upload_sources': 'yes'}),
          _exitError("Invalid argument '--sentry-define=upload_sources=yes'. "
              'upload_sources must be true or false.'));
      expect(
          () => ConfigurationValues.fromDefines(
              {'upload_native_symbols': 'TRUE'}),
          _exitError(contains('upload_native_symbols must be true or false')));
    });

    test('treats an empty boolean value as unset', () {
      final sut = ConfigurationValues.fromDefines(
          {'upload_debug_symbols': '', 'upload_native_symbols': 'false'});
      expect(sut.uploadDebugSymbols, isFalse);
    });

    test('warns about unknown keys with a suggestion', () async {
      final errors = StringBuffer();
      await Log(output: StringBuffer(), diagnostics: errors).run(() async {
        Log.current.configure(null, null);
        final sut = ConfigurationValues.fromDefines(
            {'upload_sourcemaps': 'true', 'zzz': '1', 'org': 'o'});
        expect(sut.org, 'o');
        expect(sut.uploadSourceMaps, isNull);
      });
      expect(
          errors.toString(),
          "Warning: Ignoring unknown --sentry-define key 'upload_sourcemaps'. "
          "Did you mean 'upload_source_maps'?\n"
          "Warning: Ignoring unknown --sentry-define key 'zzz'.\n");
    });
  });

  group('usage', () {
    test('lists every key and deprecated alias', () {
      final usage = CliArguments.usage;
      for (final key in [...configKeys, ...deprecatedConfigKeys.keys]) {
        expect(usage, contains('  $key'));
      }
      expect(usage, contains('upload_sources=<true|false>'));
    });
  });

  group('key table', () {
    test('matches the keys and types ConfigurationValues reads', () {
      final reader = _RecordingReader();
      ConfigurationValues.fromReader(reader);
      expect(reader.keys.toSet(), configKeys.toSet());
      expect(reader.boolKeys, boolConfigKeys);
      expect(reader.deprecated, deprecatedConfigKeys);
    });
  });

  test('pluginVersion matches pubspec.yaml', () {
    final pubspec = loadYaml(File('pubspec.yaml').readAsStringSync()) as Map;
    expect(pluginVersion, pubspec['version']);
  });
}

class _RecordingReader implements ConfigReader {
  final keys = <String>[];
  final boolKeys = <String>{};
  final deprecated = <String, String>{};

  void _record(String key, String? deprecatedKey) {
    keys.add(key);
    if (deprecatedKey != null) deprecated[deprecatedKey] = key;
  }

  @override
  bool? getBool(String key, {String? deprecatedKey}) {
    _record(key, deprecatedKey);
    boolKeys.add(key);
    return null;
  }

  @override
  String? getString(String key, {String? deprecatedKey}) {
    _record(key, deprecatedKey);
    return null;
  }

  @override
  List<String>? getList(String key, {String? deprecatedKey}) {
    _record(key, deprecatedKey);
    return null;
  }

  @override
  bool contains(String key) => false;
}
