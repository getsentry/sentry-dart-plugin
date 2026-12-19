import 'dart:io';

import 'package:file/file.dart' show FileSystem;
import 'package:file/memory.dart';
import 'package:process/process.dart';
import 'package:sentry_dart_plugin/sentry_dart_plugin.dart';
import 'package:sentry_dart_plugin/src/cli/host_platform.dart';
import 'package:sentry_dart_plugin/src/cli/setup.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:sentry_dart_plugin/src/version.dart';
import 'package:test/test.dart';

import 'plugin_test.dart' show MockCLI, MockProcessManager;

void main() {
  final plugin = SentryDartPlugin();
  late MemoryFileSystem fs;
  late MockProcessManager processes;
  late _CountingCLI cliSetup;
  late _Capture output;
  late _Capture errors;

  Future<int> run(List<String> arguments) => IOOverrides.runZoned(
        () => plugin.run(arguments),
        stdout: () => output,
        stderr: () => errors,
      );

  void expectNoSetup() {
    expect(processes.commandLog, isEmpty, reason: 'no child process');
    expect(cliSetup.calls, 0, reason: 'no sentry-cli download or check');
  }

  setUp(() {
    fs = MemoryFileSystem.test();
    fs.file('pubspec.yaml').writeAsStringSync('''
name: demo
version: 1.0.0
sentry:
  org: o
  project: p
  auth_token: t
  upload_debug_symbols: false
  commits: false
  finalize_release: true
''');
    processes = MockProcessManager();
    cliSetup = _CountingCLI();
    injector.registerSingleton<ProcessManager>(() => processes, override: true);
    injector.registerSingleton<FileSystem>(() => fs, override: true);
    injector.registerSingleton<CLISetup>(() => cliSetup, override: true);
    output = _Capture();
    errors = _Capture();
  });

  group('help and version', () {
    for (final arguments in [
      ['--help'],
      ['-h'],
      ['--sentry-define=org=o', '--help'],
      ['--bogus', '-h'],
    ]) {
      test('$arguments prints usage without setup', () async {
        expect(await run(arguments), 0);
        expect(output.text, startsWith('Uploads debug symbols'));
        expect(output.text, contains('--sentry-define=<key>=<value>'));
        expect(errors.text, isEmpty);
        expectNoSetup();
      });
    }

    test('--version prints the plugin version without setup', () async {
      expect(await run(['--version']), 0);
      expect(output.text, 'sentry_dart_plugin $pluginVersion\n');
      expect(errors.text, isEmpty);
      expectNoSetup();
    });

    test('work outside a configured project', () async {
      fs.file('pubspec.yaml').deleteSync();
      expect(await run(['--help']), 0);
      expect(await run(['--version']), 0);
      expect(errors.text, isEmpty);
      expectNoSetup();
    });
  });

  group('invalid arguments fail with code 2 before setup', () {
    const cases = {
      '--sentry-defines=auth_token=secret': 'Unknown argument.',
      'secret': 'Unknown argument.',
      '--sentry-define=auth_token:secret': 'Invalid argument.',
      '--sentry-define': 'Invalid argument.',
      '--sentry-define=upload_sources=yes':
          'upload_sources must be true or false.',
      '--sentry-define=log_level=loud': 'Invalid log_level.',
    };
    cases.forEach((argument, message) {
      test(argument, () async {
        expect(await run([argument]), 2);
        expect(errors.text, contains(message));
        expect(errors.text, isNot(contains('secret')));
        expect(output.text, isEmpty);
        expectNoSetup();
      });
    });
  });

  group('unknown keys warn and the run continues', () {
    test('--sentry-define', () async {
      expect(await run(['--sentry-define=upload_sourcemaps=true']), 0);
      expect(
          errors.lines,
          contains("Warning: Ignoring unknown --sentry-define key "
              "'upload_sourcemaps'. Did you mean 'upload_source_maps'?"));
      expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
    });

    test('pubspec.yaml sentry block', () async {
      fs.file('pubspec.yaml').writeAsStringSync('  finalise_release: false\n',
          mode: FileMode.append);
      expect(await run([]), 0);
      expect(
          errors.lines,
          contains("Warning: Ignoring unknown key 'sentry.finalise_release' "
              "in pubspec.yaml at line 10. Did you mean 'finalize_release'?"));
    });

    test('sentry.properties, ignoring sentry-cli dotted keys', () async {
      fs.file('sentry.properties').writeAsStringSync('''
defaults.org=o
auth.token=t
prject=p
''');
      expect(await run([]), 0);
      expect(errors.lines, [
        "Warning: Ignoring unknown key 'prject' in sentry.properties. "
            "Did you mean 'project'?"
      ]);
    });

    test('deprecated aliases are not unknown', () async {
      expect(await run(['--sentry-define=include_native_sources=false']), 0);
      expect(errors.text, isNot(contains('unknown')));
    });
  });

  group('release', () {
    void writePubspec(String header) =>
        fs.file('pubspec.yaml').writeAsStringSync('''
$header
sentry:
  org: o
  project: p
  auth_token: t
  upload_debug_symbols: false
  commits: false
''');

    test('explains a missing version before setup', () async {
      writePubspec('name: demo');
      expect(await run([]), 1);
      expect(
          errors.lines,
          contains('Error: Cannot derive the release: no version is set. '
              'Add version to pubspec.yaml or set version with '
              '--sentry-define=version=<value>, or set the release with '
              'SENTRY_RELEASE or --sentry-define=release=<release>.'));
      expect(output.text, isNot(contains('null')));
      expectNoSetup();
    });

    test('a null sentry version counts as missing', () async {
      writePubspec('name: demo');
      fs
          .file('pubspec.yaml')
          .writeAsStringSync('  version: null\n', mode: FileMode.append);
      expect(await run([]), 1);
      expect(errors.text, contains('Cannot derive the release: no version'));
      expect(output.text, isNot(contains('null')));
      expectNoSetup();
    });

    test('a null sentry version falls back to the pubspec version', () async {
      writePubspec('name: demo\nversion: 1.0.0');
      fs
          .file('pubspec.yaml')
          .writeAsStringSync('  version: null\n', mode: FileMode.append);
      expect(await run([]), 0);
      expect(output.lines.first, 'Sentry release demo@1.0.0 (o/p)');
    });

    test('explains a missing name before setup', () async {
      writePubspec('version: 1.0.0');
      expect(await run([]), 1);
      expect(errors.text, contains('Cannot derive the release: no name'));
      expectNoSetup();
    });

    test('an explicit release works without a pubspec version', () async {
      writePubspec('name: demo');
      expect(await run(['--sentry-define=release=demo@2.0.0']), 0);
      expect(output.lines.first, 'Sentry release demo@2.0.0 (o/p)');
      expect(
          processes.commandLog,
          contains('${MockCLI.name} --auth-token t releases --org o '
              '--project p finalize demo@2.0.0'));
    });

    test('a name that already holds the version needs no version', () async {
      writePubspec('name: demo');
      expect(await run(['--sentry-define=name=demo@3.0.0']), 0);
      expect(output.lines.first, 'Sentry release demo@3.0.0 (o/p)');
    });
  });
  group('bin/sentry_dart_plugin.dart', () {
    final script = File('bin/sentry_dart_plugin.dart').absolute.path;
    late Directory empty;

    setUp(() => empty = Directory.systemTemp.createTempSync('sdp-entry-'));
    tearDown(() => empty.deleteSync(recursive: true));

    Future<ProcessResult> start(List<String> arguments) =>
        Process.run(Platform.resolvedExecutable, ['run', script, ...arguments],
            workingDirectory: empty.path);

    test('handles help, version and bad arguments outside a project', () async {
      final version = await start(['--version']);
      expect(version.exitCode, 0);
      expect(version.stdout, 'sentry_dart_plugin $pluginVersion\n');

      final help = await start(['--help']);
      expect(help.exitCode, 0);
      expect(help.stdout, contains('Usage: dart run sentry_dart_plugin'));

      final bad = await start(['--sentry-defines=org=o']);
      expect(bad.exitCode, 2);
      expect(bad.stderr, contains('Unknown argument.'));

      // Nothing downloaded or written in the working directory.
      expect(empty.listSync(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}

class _CountingCLI extends MockCLI {
  var calls = 0;

  @override
  Future<String> download(HostPlatform platform, String directory,
      String cdnUrl, String? overrideVersion) {
    calls++;
    return super.download(platform, directory, cdnUrl, overrideVersion);
  }

  @override
  Future<void> check(HostPlatform platform, String path, String cdnUrl,
      String? overrideVersion) {
    calls++;
    return super.check(platform, path, cdnUrl, overrideVersion);
  }
}

class _Capture implements Stdout {
  final _buffer = StringBuffer();

  String get text => _buffer.toString();
  List<String> get lines =>
      text.split('\n').where((line) => line.isNotEmpty).toList();

  @override
  bool get hasTerminal => false;
  @override
  bool get supportsAnsiEscapes => false;
  @override
  void write(Object? object) => _buffer.write(object);
  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
