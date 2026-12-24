import 'dart:convert';
import 'dart:io';

import 'package:process/process.dart';
import 'package:test/test.dart';

import 'package:sentry_dart_plugin/src/configuration.dart';
import 'package:sentry_dart_plugin/src/symbol_maps/dart_symbol_map_uploader.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:sentry_dart_plugin/src/utils/log.dart';

void main() {
  group('DartMapUploader.upload', () {
    late MockProcessManager pm;

    setUp(() {
      pm = MockProcessManager();
      injector.registerSingleton<ProcessManager>(() => pm, override: true);
    });

    test('emits one upload command per debug file with configured options',
        () async {
      final config = Configuration()
        ..cliPath = 'mock-cli'
        ..url = 'https://example.invalid'
        ..authToken = 'token'
        ..logLevel = 'debug'
        ..org = 'my-org'
        ..project = 'my-proj';

      final map = '/abs/path/obfuscation.map';
      final debugFiles = <String>[
        '/a/app.android-arm.symbols',
        '/b/App.framework.dSYM/Contents/Resources/DWARF/App',
      ];

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: config,
        symbolMapPath: map,
        debugFilePaths: debugFiles,
      );

      expect(pm.commandLog.length, 4);
      expect(
        pm.commandLog[0],
        equals(
          'mock-cli --log-level debug debug-files check --json ${debugFiles[0]}',
        ),
      );
      const env = {
        'SENTRY_URL': 'https://example.invalid',
        'SENTRY_HOST': 'https://example.invalid',
        'SENTRY_AUTH_TOKEN': 'token',
        'SENTRY_FORCE_ENV_TOKEN': '1',
      };
      expect(
        pm.commandLog[1],
        equals(
          'mock-cli dart-symbol-map upload --debug-id $_debugId '
          '--log-level debug --org my-org --project my-proj $map',
        ),
      );
      expect(pm.environmentLog[1], env);
      expect(
        pm.commandLog[2],
        equals(
          'mock-cli --log-level debug debug-files check --json ${debugFiles[1]}',
        ),
      );
      expect(
        pm.commandLog[3],
        equals(
          'mock-cli dart-symbol-map upload --debug-id $_debugId '
          '--log-level debug --org my-org --project my-proj $map',
        ),
      );
      expect(pm.environmentLog[3], env);
    });

    test('omits optional flags when not configured', () async {
      final config = Configuration()
        ..cliPath = 'mock-cli'
        ..url = null
        ..authToken = null
        ..logLevel = null
        ..org = null
        ..project = null;

      final map = '/m/map.json';
      final debugFiles = <String>['/d/file.symbols'];

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: config,
        symbolMapPath: map,
        debugFilePaths: debugFiles,
      );

      expect(pm.commandLog.length, 2);
      expect(
        pm.commandLog[0],
        equals('mock-cli debug-files check --json ${debugFiles.single}'),
      );
      expect(
        pm.commandLog[1],
        equals('mock-cli dart-symbol-map upload --debug-id $_debugId $map'),
      );
      expect(pm.environmentLog[1], isNull);
    });

    test('skips the upload when the debug id cannot be resolved', () async {
      pm.handleStart = (List<Object> command) async => MockProcess(0);

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: '/map.json',
        debugFilePaths: <String>['/a.symbols', '/b.symbols'],
      );

      expect(pm.commandLog, <String>[
        'mock-cli debug-files check --json /a.symbols',
        'mock-cli debug-files check --json /b.symbols',
      ]);
    });

    test('waits for debug-id stdout before uploading each map', () async {
      final mapFile = await _createTempMapFile();
      final uploadedMapContents = <String>[];
      pm.handleStart = (List<Object> command) async {
        if (command.contains('dart-symbol-map')) {
          uploadedMapContents.add(
            await File(command.last.toString()).readAsString(),
          );
          return MockProcess(0);
        }

        final bool isArm64 = command.last.toString().contains('arm64');
        return MockProcess(
          0,
          stdoutText:
              _debugCheckJson(isArm64 ? 'debug-id-arm64' : 'debug-id-arm'),
          stdoutDelay:
              isArm64 ? const Duration(milliseconds: 20) : Duration.zero,
          exitCodeDelay:
              isArm64 ? Duration.zero : const Duration(milliseconds: 20),
        );
      };

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: mapFile.path,
        debugFilePaths: <String>[
          '/debug/app.android-arm.symbols',
          '/debug/app.android-arm64.symbols',
        ],
      );

      expect(uploadedMapContents, <String>[
        _mapWithDebugId('debug-id-arm'),
        _mapWithDebugId('debug-id-arm64'),
      ]);
      // The marker is only needed for upload and must not remain on the
      // user-provided obfuscation map after all uploads finish.
      expect(
          await mapFile.readAsString(), jsonEncode(<String>['symbol', 'name']));
    });

    for (final contents in ['{}', '{']) {
      test('warns once for invalid map $contents across uploads and cleanup',
          () async {
        final map = await _createTempMapFile();
        await map.writeAsString(contents);
        final errors = StringBuffer();
        final log = Log(output: StringBuffer(), diagnostics: errors);
        var uploads = 0;
        final uploadedPaths = <String>[];
        pm.handleStart = (args) async {
          if (args.contains('dart-symbol-map')) {
            uploadedPaths.add(_uploadedMapPath(args));
            return ++uploads == 1
                ? MockProcess(0)
                : MockProcess(17, stderrText: 'error: map rejected');
          }
          return MockProcess(0, stdoutText: _debugCheckJson('some-id'));
        };

        await expectLater(
            log.run(() => DartSymbolMapUploader.addDebugIdMarkerAndUpload(
                  config: _minimalConfig(),
                  symbolMapPath: map.path,
                  debugFilePaths: ['arm.symbols', 'arm64.symbols'],
                )),
            throwsA(isA<ExitError>().having((e) => e.code, 'exit code', 17)));
        expect(uploads, 2);
        expect(log.warnings, 1);
        expect(errors.toString(),
            contains(contents == '{}' ? 'not an array' : 'FormatException'));
        expect(await map.readAsString(), contents);
        expect(uploadedPaths, [map.path, map.path]);
      });
    }

    test('leaves the original map byte-for-byte unchanged after an upload',
        () async {
      final mapFile = await _createTempMapFile(contents: _prettyMap);
      final originalBytes = await mapFile.readAsBytes();
      pm.handleStart = _respond(debugIds: {'arm.symbols': 'debug-id-arm'});

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: mapFile.path,
        debugFilePaths: ['arm.symbols'],
      );

      expect(await mapFile.readAsBytes(), originalBytes);
    });

    test(
        'leaves the original map byte-for-byte unchanged after a failed upload',
        () async {
      final mapFile = await _createTempMapFile(contents: _prettyMap);
      final originalBytes = await mapFile.readAsBytes();
      pm.handleStart = _respond(
        debugIds: {'arm.symbols': 'debug-id-arm'},
        uploadExitCode: 1,
      );

      await expectLater(
        DartSymbolMapUploader.addDebugIdMarkerAndUpload(
          config: _minimalConfig(),
          symbolMapPath: mapFile.path,
          debugFilePaths: ['arm.symbols'],
        ),
        throwsA(isA<ExitError>()),
      );

      expect(await mapFile.readAsBytes(), originalBytes);
    });

    test('uploads a temporary copy while the original stays unchanged',
        () async {
      final mapFile = await _createTempMapFile(contents: _prettyMap);
      final originalBytes = await mapFile.readAsBytes();
      final uploadedPaths = <String>[];
      final uploadedContents = <String>[];
      final originalDuringUpload = <List<int>>[];
      pm.handleStart = _respond(
        debugIds: {'arm.symbols': 'debug-id-arm'},
        onUpload: (path) async {
          uploadedPaths.add(path);
          uploadedContents.add(await File(path).readAsString());
          originalDuringUpload.add(await mapFile.readAsBytes());
        },
      );

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: mapFile.path,
        debugFilePaths: ['arm.symbols'],
      );

      expect(uploadedPaths, hasLength(1));
      expect(uploadedPaths.single, isNot(mapFile.path));
      // sentry-cli names the uploaded object after the file.
      expect(_basename(uploadedPaths.single), _basename(mapFile.path));
      expect(uploadedContents, [_mapWithDebugId('debug-id-arm')]);
      expect(originalDuringUpload, [originalBytes]);
    });

    test('gives each upload a copy marked with its own debug ID', () async {
      final mapFile = await _createTempMapFile();
      final uploadedPaths = <String>[];
      final uploadedContents = <String>[];
      pm.handleStart = _respond(
        debugIds: {
          'arm.symbols': 'debug-id-arm',
          'arm64.symbols': 'debug-id-arm64',
        },
        onUpload: (path) async {
          uploadedPaths.add(path);
          uploadedContents.add(await File(path).readAsString());
        },
      );

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: mapFile.path,
        debugFilePaths: ['arm.symbols', 'arm64.symbols'],
      );

      expect(uploadedPaths, everyElement(isNot(mapFile.path)));
      expect(uploadedContents, [
        _mapWithDebugId('debug-id-arm'),
        _mapWithDebugId('debug-id-arm64'),
      ]);
    });

    test('skips the upload when a later debug ID lookup fails', () async {
      final mapFile = await _createTempMapFile();
      final originalBytes = await mapFile.readAsBytes();
      final uploadedPaths = <String>[];
      final uploadedContents = <String>[];
      pm.handleStart = _respond(
        debugIds: {'arm.symbols': 'debug-id-arm'},
        onUpload: (path) async {
          uploadedPaths.add(path);
          uploadedContents.add(await File(path).readAsString());
        },
      );

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: mapFile.path,
        debugFilePaths: ['arm.symbols', 'missing.symbols'],
      );

      expect(uploadedPaths, everyElement(isNot(mapFile.path)));
      expect(uploadedContents, [_mapWithDebugId('debug-id-arm')]);
      expect(await mapFile.readAsBytes(), originalBytes);
    });

    test('replaces a marker left by an older version only in the copies',
        () async {
      const staleMap = '[\n  "SENTRY_DEBUG_ID_MARKER",\n  "old-id",\n'
          '  "symbol",\n  "name"\n]\n';
      final mapFile = await _createTempMapFile(contents: staleMap);
      final uploadedContents = <String>[];
      pm.handleStart = _respond(
        debugIds: {'arm.symbols': 'debug-id-arm'},
        onUpload: (path) async =>
            uploadedContents.add(await File(path).readAsString()),
      );

      await DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: _minimalConfig(),
        symbolMapPath: mapFile.path,
        debugFilePaths: ['arm.symbols'],
      );

      expect(uploadedContents, [_mapWithDebugId('debug-id-arm')]);
      expect(await mapFile.readAsString(), staleMap);
    });

    for (final uploadExitCode in [0, 1]) {
      test(
          'deletes the temporary directory after an upload exiting '
          '$uploadExitCode', () async {
        final mapFile = await _createTempMapFile();
        final uploadedPaths = <String>[];
        pm.handleStart = _respond(
          debugIds: {'arm.symbols': 'debug-id-arm'},
          uploadExitCode: uploadExitCode,
          onUpload: (path) async => uploadedPaths.add(path),
        );

        final upload = DartSymbolMapUploader.addDebugIdMarkerAndUpload(
          config: _minimalConfig(),
          symbolMapPath: mapFile.path,
          debugFilePaths: ['arm.symbols'],
        );
        if (uploadExitCode == 0) {
          await upload;
        } else {
          await expectLater(upload, throwsA(isA<ExitError>()));
        }

        expect(uploadedPaths, hasLength(1));
        expect(await File(uploadedPaths.single).parent.exists(), isFalse);
      });
    }

    test(
        'uploads the original path with one warning when a copy cannot be '
        'written', () async {
      final mapFile = await _createTempMapFile(contents: _prettyMap);
      final originalBytes = await mapFile.readAsBytes();
      // The uploader creates its directory in this test's own system temp,
      // so the test can remove it without touching other uploads.
      final systemTemp = await Directory.systemTemp.createTemp(
        'sentry-dart-symbol-map-test-system-temp-',
      );
      addTearDown(() => systemTemp.delete(recursive: true));
      final errors = StringBuffer();
      final log = Log(output: StringBuffer(), diagnostics: errors);
      final uploadedPaths = <String>[];
      final deletedDirs = <String>[];
      final respond = _respond(
        debugIds: {
          'arm.symbols': 'debug-id-arm',
          'arm64.symbols': 'debug-id-arm64',
        },
        onUpload: (path) async => uploadedPaths.add(path),
      );
      pm.handleStart = (command) async {
        // Removing the temp directory after it was created makes every copy
        // write fail, like a temp volume that filled up.
        await for (final entity in systemTemp.list()) {
          deletedDirs.add(entity.path);
          await entity.delete(recursive: true);
        }
        return respond(command);
      };

      await IOOverrides.runZoned(
        () => log.run(() => DartSymbolMapUploader.addDebugIdMarkerAndUpload(
              config: _minimalConfig(),
              symbolMapPath: mapFile.path,
              debugFilePaths: ['arm.symbols', 'arm64.symbols'],
            )),
        getSystemTempDirectory: () => systemTemp,
      );

      expect(deletedDirs, hasLength(1));
      expect(uploadedPaths, [mapFile.path, mapFile.path]);
      expect(log.warnings, 1);
      expect(errors.toString(), contains('Failed to write'));
      expect(await mapFile.readAsBytes(), originalBytes);
    });

    test('propagates non-zero exit codes via ExitError', () async {
      // First debug-id check succeeds, then the first upload fails.
      pm.exitCodes = <int>[0, 1];

      final config = Configuration()
        ..cliPath = 'mock-cli'
        ..org = 'o'
        ..project = 'p'
        ..url = null
        ..authToken = null
        ..logLevel = null;

      final call = DartSymbolMapUploader.addDebugIdMarkerAndUpload(
        config: config,
        symbolMapPath: '/map.json',
        debugFilePaths: <String>['/debug.symbols', '/ignored.second'],
      );

      await expectLater(call, throwsA(isA<ExitError>()));
      // Only the first pair of commands (check + upload) should have been issued
      // because the first upload fails and throws.
      expect(pm.commandLog.length, 2);
    });
  });
}

Configuration _minimalConfig() => Configuration()
  ..cliPath = 'mock-cli'
  ..org = 'o'
  ..project = 'p'
  ..url = null
  ..authToken = null
  ..logLevel = null;

Future<File> _createTempMapFile({String? contents}) async {
  final tempDir = await Directory.systemTemp.createTemp(
    'sentry-dart-symbol-map-test-',
  );
  addTearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  final mapFile = File(
    '${tempDir.path}${Platform.pathSeparator}obfuscation_map.json',
  );
  await mapFile
      .writeAsString(contents ?? jsonEncode(<String>['symbol', 'name']));
  return mapFile;
}

const _debugId = '29267f0e-9516-7c5b-7f53-a9d491e125f2';

/// A pretty-printed map with a trailing newline, which `jsonEncode` would not
/// reproduce if the file were rewritten.
const _prettyMap = '[\n  "symbol",\n  "name"\n]\n';

String _uploadedMapPath(List<Object> command) => command.last.toString();

String _basename(String path) => path.split(Platform.pathSeparator).last;

/// Answers debug ID checks from [debugIds] (exit 1 for unknown files) and
/// map uploads with [uploadExitCode], calling [onUpload] with the map path
/// while the upload runs.
Future<Process> Function(List<Object> command) _respond({
  required Map<String, String> debugIds,
  int uploadExitCode = 0,
  Future<void> Function(String mapPath)? onUpload,
}) =>
    (command) async {
      if (command.contains('dart-symbol-map')) {
        await onUpload?.call(_uploadedMapPath(command));
        return MockProcess(uploadExitCode,
            stderrText: uploadExitCode == 0 ? '' : 'error: map rejected');
      }
      final debugId = debugIds[command.last.toString()];
      return debugId == null
          ? MockProcess(1, stderrText: 'error: not a debug file')
          : MockProcess(0, stdoutText: _debugCheckJson(debugId));
    };

String _debugCheckJson(String debugId) => jsonEncode(<String, Object>{
      'objects': <Map<String, String>>[
        <String, String>{'debugId': debugId},
      ],
    });

String _mapWithDebugId(String debugId) => jsonEncode(<String>[
      'SENTRY_DEBUG_ID_MARKER',
      debugId,
      'symbol',
      'name',
    ]);

class MockProcessManager implements ProcessManager {
  final List<String> commandLog = <String>[];
  final List<Map<String, String>?> environmentLog = <Map<String, String>?>[];
  List<int> exitCodes = <int>[]; // optional per-start exit codes
  Future<Process> Function(List<Object> command)? handleStart;

  @override
  bool canRun(executable, {String? workingDirectory}) => true;

  @override
  bool killPid(int pid, [ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  Future<ProcessResult> run(List<Object> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      covariant Encoding? stdoutEncoding = systemEncoding,
      covariant Encoding? stderrEncoding = systemEncoding}) async {
    return runSync(command);
  }

  @override
  ProcessResult runSync(List<Object> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      covariant Encoding? stdoutEncoding = systemEncoding,
      covariant Encoding? stderrEncoding = systemEncoding}) {
    commandLog.add(command.join(' '));
    environmentLog.add(
        environment == null ? null : Map<String, String>.from(environment));
    final int code = exitCodes.isNotEmpty ? exitCodes.removeAt(0) : 0;
    return ProcessResult(
        -1, code, command.contains('--version') ? '4.0.0' : null, null);
  }

  @override
  Future<Process> start(List<Object> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      ProcessStartMode mode = ProcessStartMode.normal}) async {
    commandLog.add(command.join(' '));
    environmentLog.add(
        environment == null ? null : Map<String, String>.from(environment));
    if (handleStart != null) {
      return handleStart!(command);
    }

    final int code = exitCodes.isNotEmpty ? exitCodes.removeAt(0) : 0;
    return MockProcess(
      code,
      stdoutText: command.contains('check') ? _debugCheckJson(_debugId) : '',
    );
  }
}

class MockProcess implements Process {
  final int _exitCode;
  final String stdoutText;
  final String stderrText;
  final Duration stdoutDelay;
  final Duration stderrDelay;
  final Duration exitCodeDelay;

  MockProcess(
    this._exitCode, {
    this.stdoutText = '',
    this.stderrText = '',
    this.stdoutDelay = Duration.zero,
    this.stderrDelay = Duration.zero,
    this.exitCodeDelay = Duration.zero,
  });

  @override
  Future<int> get exitCode async {
    if (exitCodeDelay != Duration.zero) {
      await Future<void>.delayed(exitCodeDelay);
    }
    return _exitCode;
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;

  @override
  int get pid => -1;

  @override
  Stream<List<int>> get stderr => _delayedTextStream(stderrText, stderrDelay);

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  Stream<List<int>> get stdout => _delayedTextStream(stdoutText, stdoutDelay);

  Stream<List<int>> _delayedTextStream(String text, Duration delay) async* {
    if (delay != Duration.zero) {
      await Future<void>.delayed(delay);
    }
    if (text.isNotEmpty) {
      yield utf8.encode(text);
    }
  }
}
