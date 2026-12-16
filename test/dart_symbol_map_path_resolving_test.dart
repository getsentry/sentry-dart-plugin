import 'dart:convert';
import 'dart:io' as io;

import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:file/memory.dart';
import 'package:process/process.dart';
import 'package:test/test.dart';

import 'package:sentry_dart_plugin/src/configuration.dart';
import 'package:sentry_dart_plugin/src/symbol_maps/dart_symbol_map.dart';
import 'package:sentry_dart_plugin/src/symbol_maps/dart_symbol_map_detector.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:sentry_dart_plugin/src/utils/log.dart';
import 'package:sentry_dart_plugin/src/utils/path.dart';

import 'dart_symbol_map_uploader_test.dart'
    show MockProcess, MockProcessManager;

void main() {
  group('resolveFilePath for dartSymbolMapPath', () {
    test('returns absolute path for absolute input', () async {
      final fs = MemoryFileSystem(style: FileSystemStyle.posix);
      final projectRoot = fs.directory('/proj')..createSync(recursive: true);
      fs.currentDirectory = projectRoot;

      final absolutePath = '/proj/maps/obfuscation.json';
      fs.file(absolutePath).createSync(recursive: true);

      final config = Configuration()..dartSymbolMapPath = absolutePath;

      final result = await resolveFilePath(
        fs: fs,
        rawPath: config.dartSymbolMapPath,
        missingPathWarning:
            "Skipping Dart symbol map uploads: no 'dart_symbol_map_path' provided.",
        fileNotFoundWarning:
            "Skipping Dart symbol map uploads: Dart symbol map file not found at '${config.dartSymbolMapPath}'.",
      );
      expect(result, equals(absolutePath));
    });

    test('resolves relative path to absolute when file exists', () async {
      final fs = MemoryFileSystem(style: FileSystemStyle.posix);
      final projectRoot = fs.directory('/root')..createSync(recursive: true);
      fs.currentDirectory = projectRoot;

      final rel = 'build/app/obfuscation.map';
      final abs = '/root/build/app/obfuscation.map';
      fs.file(abs).createSync(recursive: true);

      final config = Configuration()
        ..buildFilesFolder = '/root/build'
        ..symbolsFolder = '/root/symbols'
        ..dartSymbolMapPath = rel;

      final result = await resolveFilePath(
        fs: fs,
        rawPath: config.dartSymbolMapPath,
        missingPathWarning:
            "Skipping Dart symbol map uploads: no 'dart_symbol_map_path' provided.",
        fileNotFoundWarning:
            "Skipping Dart symbol map uploads: Dart symbol map file not found at '${config.dartSymbolMapPath}'.",
      );
      expect(result, equals(abs));
    });

    test('returns null and warns when path not provided', () async {
      final fs = MemoryFileSystem(style: FileSystemStyle.posix);
      final projectRoot = fs.directory('/x')..createSync(recursive: true);
      fs.currentDirectory = projectRoot;

      final config = Configuration()..dartSymbolMapPath = null;

      final result = await resolveFilePath(
        fs: fs,
        rawPath: config.dartSymbolMapPath,
        missingPathWarning:
            "Skipping Dart symbol map uploads: no 'dart_symbol_map_path' provided.",
        fileNotFoundWarning:
            "Skipping Dart symbol map uploads: Dart symbol map file not found at '${config.dartSymbolMapPath}'.",
      );
      expect(result, isNull);
    });

    test('returns null and warns when file does not exist', () async {
      final fs = MemoryFileSystem(style: FileSystemStyle.posix);
      final projectRoot = fs.directory('/p')..createSync(recursive: true);
      fs.currentDirectory = projectRoot;

      final config = Configuration()..dartSymbolMapPath = 'missing.map';

      final result = await resolveFilePath(
        fs: fs,
        rawPath: config.dartSymbolMapPath,
        missingPathWarning:
            "Skipping Dart symbol map uploads: no 'dart_symbol_map_path' provided.",
        fileNotFoundWarning:
            "Skipping Dart symbol map uploads: Dart symbol map file not found at '${config.dartSymbolMapPath}'.",
      );
      expect(result, isNull);
    });
  });

  group('detectDartSymbolMap', () {
    late Fixture fixture;

    setUp(() => fixture = Fixture());

    test('uses the map in build/app', () async {
      fixture.writeMap('build/app/obfuscation.map.json');

      final result = await fixture.detect();

      expect(result, '/proj/build/app/obfuscation.map.json');
      expect(fixture.log.warnings, 0);
      expect(
          fixture.output.toString(),
          contains('Auto-detected Dart obfuscation map at '
              "'/proj/build/app/obfuscation.map.json'."));
    });

    test('uses the map in an explicit symbols_path', () async {
      fixture.writeMap('out/android/map.json');
      fixture.fs.file('out/android/app.android-arm64.symbols').createSync();

      final result = await fixture.detect(symbolsPath: 'out/android');

      expect(result, '/proj/out/android/map.json');
      expect(fixture.log.warnings, 0);
      expect(fixture.output.toString(),
          contains("Auto-detected Dart obfuscation map at '$result'."));
    });

    test('warns, lists both maps, and skips when both locations have one',
        () async {
      fixture.writeMap('build/app/obfuscation.map.json');
      fixture.writeMap('out/android/map.json');

      final result = await fixture.detect(symbolsPath: 'out/android');

      expect(result, isNull);
      expect(fixture.log.warnings, 1);
      final warning = fixture.errors.toString();
      expect(warning, contains('/proj/build/app/obfuscation.map.json'));
      expect(warning, contains('/proj/out/android/map.json'));
      expect(warning, contains('dart_symbol_map_path'));
      expect(fixture.output.toString(), isNot(contains('Auto-detected')));
    });

    test('does not search the default symbols_path', () async {
      fixture.writeMap('map.json');

      final result = await fixture.detect();

      expect(result, isNull);
      expect(fixture.log.warnings, 0);
    });

    test('does not search an explicit symbols_path that is the project root',
        () async {
      fixture.writeMap('map.json');

      final result = await fixture.detect(symbolsPath: './');

      expect(result, isNull);
      expect(fixture.log.warnings, 0);
    });

    test('does not search subdirectories of symbols_path', () async {
      fixture.writeMap('out/android/nested/map.json');

      final result = await fixture.detect(symbolsPath: 'out/android');

      expect(result, isNull);
      expect(fixture.log.warnings, 0);
    });

    test('uses <build_path>/app/obfuscation.map.json for a custom build_path',
        () async {
      fixture.writeMap('build/app/obfuscation.map.json');
      fixture.writeMap('custom/app/obfuscation.map.json');

      final result = await fixture.detect(buildPath: 'custom');

      expect(result, '/proj/custom/app/obfuscation.map.json');
      expect(fixture.log.warnings, 0);
    });

    test('counts a map found through both locations once', () async {
      fixture.writeMap('build/app/obfuscation.map.json');

      final result = await fixture.detect(symbolsPath: 'build/app');

      expect(result, '/proj/build/app/obfuscation.map.json');
      expect(fixture.log.warnings, 0);
    });

    for (final entry in {
      'invalid JSON': '["a", "b"',
      'an object': '{"a": "b"}',
      'an odd-length array': '["a", "b", "c"]',
      'a nested array': '[["a"], ["b"]]',
      'an array with non-strings': '[1, 2]',
      'an empty array': '[]',
    }.entries) {
      test('ignores ${entry.key} without a warning', () async {
        fixture.fs.file('build/app/obfuscation.map.json')
          ..createSync(recursive: true)
          ..writeAsStringSync(entry.value);
        fixture.fs.file('out/android/map.json')
          ..createSync(recursive: true)
          ..writeAsStringSync(entry.value);
        fixture.writeMap('out/android/obfuscation_map.json');

        final result = await fixture.detect(symbolsPath: 'out/android');

        expect(result, '/proj/out/android/obfuscation_map.json');
        expect(fixture.log.warnings, 0);
      });
    }

    test('does not search a symbols_path that links to the project root',
        () async {
      fixture.writeMap('map.json');
      fixture.fs.link('/proj/syms').createSync('/proj');

      final result = await fixture.detect(symbolsPath: 'syms');

      expect(result, isNull);
      expect(fixture.log.warnings, 0);
    });

    for (final name in [
      'obfuscation.map.json',
      'map.json',
      'obfuscation-map.json',
      'obfuscation_map.json',
    ]) {
      test('detects $name in symbols_path', () async {
        fixture.writeMap('out/android/$name');

        final result = await fixture.detect(symbolsPath: 'out/android');

        expect(result, '/proj/out/android/$name');
      });
    }

    test('ignores other JSON files in symbols_path', () async {
      fixture.writeMap('out/android/strings.json');

      final result = await fixture.detect(symbolsPath: 'out/android');

      expect(result, isNull);
      expect(fixture.log.warnings, 0);
    });

    test('returns null without a warning when nothing is found', () async {
      final result = await fixture.detect(symbolsPath: 'out/android');

      expect(result, isNull);
      expect(fixture.log.warnings, 0);
      expect(fixture.output.toString(),
          contains("no 'dart_symbol_map_path' provided"));
    });
  });

  group('uploadDartSymbolMap', () {
    late Fixture fixture;
    late MockProcessManager pm;

    setUp(() {
      fixture = Fixture();
      pm = MockProcessManager();
      injector.registerSingleton<ProcessManager>(() => pm, override: true);
      fixture.fs.file('out/android/app.android-arm64.symbols')
        ..createSync(recursive: true)
        ..writeAsStringSync('fake');
    });

    Iterable<String> mapUploads() =>
        pm.commandLog.where((c) => c.contains('dart-symbol-map upload'));

    test('explicit dart_symbol_map_path wins over detection', () async {
      fixture.writeMap('build/app/obfuscation.map.json');
      fixture.writeMap('maps/explicit.json');

      await fixture.upload(
          symbolsPath: 'out/android', dartSymbolMapPath: 'maps/explicit.json');

      expect(mapUploads(), [
        endsWith('/proj/maps/explicit.json '
            '/proj/out/android/app.android-arm64.symbols'),
      ]);
      expect(fixture.output.toString(), isNot(contains('Auto-detected')));
    });

    test(
        'missing explicit dart_symbol_map_path does not fall back to detection',
        () async {
      fixture.writeMap('build/app/obfuscation.map.json');

      await fixture.upload(
          symbolsPath: 'out/android', dartSymbolMapPath: 'maps/missing.json');

      expect(pm.commandLog, isEmpty);
      expect(fixture.log.warnings, 1);
      expect(
          fixture.errors.toString(),
          contains('Dart symbol map file not found at '
              "'maps/missing.json'"));
      expect(fixture.output.toString(), isNot(contains('Auto-detected')));
    });

    test('skips the upload when several maps are found', () async {
      fixture.writeMap('build/app/obfuscation.map.json');
      fixture.writeMap('out/android/map.json');

      await fixture.upload(symbolsPath: 'out/android');

      expect(pm.commandLog, isEmpty);
      expect(fixture.log.warnings, 1);
    });
  });

  group('with a real file system', () {
    const fs = LocalFileSystem();
    late Directory temp;
    late StringBuffer output;
    late Log log;

    setUp(() {
      temp = fs.systemTempDirectory.createTempSync('dart_symbol_map_test');
      output = StringBuffer();
      log = Log(output: output, diagnostics: StringBuffer())
        ..configure('info', null);
    });

    tearDown(() => temp.deleteSync(recursive: true));

    String inTemp(String path) => fs.path.join(temp.path, path);

    File writeMap(String path, List<String> entries) => fs.file(inTemp(path))
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(entries));

    Configuration config(String symbolsPath) => Configuration()
      ..buildFilesFolder = inTemp('build')
      ..symbolsFolder = inTemp(symbolsPath)
      ..symbolsPathIsExplicit = true
      ..dartSymbolMapPath = null
      ..cliPath = 'mock-cli'
      ..org = 'o'
      ..project = 'p'
      ..url = null
      ..authToken = null
      ..logLevel = null;

    test('ignores a symlinked map file inside symbols_path', () async {
      final outside = writeMap('outside/notes.json', ['a', 'b']);
      fs.directory(inTemp('out/android')).createSync(recursive: true);
      fs.link(inTemp('out/android/map.json')).createSync(outside.path);

      final result = await log.run(
          () => detectDartSymbolMap(fs: fs, config: config('out/android')));

      expect(result, isNull);
      expect(log.warnings, 0);
    });

    test('counts a map once when symbols_path links to build/app', () async {
      final map = writeMap('build/app/obfuscation.map.json', ['a', 'b']);
      fs.link(inTemp('symbols')).createSync(inTemp('build/app'));

      final result = await log
          .run(() => detectDartSymbolMap(fs: fs, config: config('symbols')));

      expect(result, map.resolveSymbolicLinksSync());
      expect(log.warnings, 0);
    });

    test('uploads the contents of the auto-detected map', () async {
      writeMap('build/app/obfuscation.map.json', ['MaterialApp', 'ex']);
      final debugFile = fs.file(inTemp('out/android/app.android-arm64.symbols'))
        ..createSync(recursive: true)
        ..writeAsStringSync('fake');
      final uploads = <List<Object>>[];
      final pm = MockProcessManager()
        ..handleStart = (args) async {
          if (args.contains('dart-symbol-map')) {
            // Read the map the CLI receives while the upload runs.
            final mapPath = args[args.length - 2] as String;
            uploads.add(
                [jsonDecode(io.File(mapPath).readAsStringSync()), args.last]);
            return MockProcess(0);
          }
          return MockProcess(0,
              stdoutText: jsonEncode({
                'variants': [
                  {'debug_id': 'debug-id-arm64'}
                ]
              }));
        };
      injector.registerSingleton<ProcessManager>(() => pm, override: true);

      await log.run(
          () => uploadDartSymbolMap(fs: fs, config: config('out/android')));

      expect(uploads, [
        [
          ['SENTRY_DEBUG_ID_MARKER', 'debug-id-arm64', 'MaterialApp', 'ex'],
          fs.path.normalize(debugFile.absolute.path),
        ],
      ]);
    });
  });
}

class Fixture {
  Fixture() {
    fs.currentDirectory = fs.directory('/proj')..createSync(recursive: true);
    log.configure('info', null);
  }

  final fs = MemoryFileSystem(style: FileSystemStyle.posix);
  final output = StringBuffer();
  final errors = StringBuffer();
  late final log = Log(output: output, diagnostics: errors);

  void writeMap(String path) => fs.file(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(jsonEncode(['MaterialApp', 'ex', 'Scaffold', 'ey']));

  Configuration config({
    String buildPath = 'build',
    String? symbolsPath,
    String? dartSymbolMapPath,
  }) =>
      Configuration()
        ..buildFilesFolder = buildPath
        ..symbolsFolder = symbolsPath ?? Configuration.defaultSymbolsFolder
        ..symbolsPathIsExplicit = symbolsPath != null
        ..dartSymbolMapPath = dartSymbolMapPath
        ..cliPath = 'mock-cli'
        ..org = 'o'
        ..project = 'p'
        ..url = null
        ..authToken = null
        ..logLevel = null;

  Future<String?> detect({String buildPath = 'build', String? symbolsPath}) =>
      log.run(() => detectDartSymbolMap(
          fs: fs,
          config: config(buildPath: buildPath, symbolsPath: symbolsPath)));

  Future<void> upload({String? symbolsPath, String? dartSymbolMapPath}) =>
      log.run(() => uploadDartSymbolMap(
          fs: fs,
          config: config(
              symbolsPath: symbolsPath, dartSymbolMapPath: dartSymbolMapPath)));
}
