import 'dart:io';
import 'dart:convert';

import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:process/process.dart';
import 'package:sentry_dart_plugin/src/cli/host_platform.dart';
import 'package:sentry_dart_plugin/src/cli/setup.dart';
import 'package:test/test.dart';

import 'package:sentry_dart_plugin/sentry_dart_plugin.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';

import 'utils/config_file_type.dart';
import 'utils/config_formatter.dart';
import 'utils/config_writer.dart';

/// This file is used to test the legacy symbolication for web
void main() {
  final plugin = SentryDartPlugin();
  late ConfigWriter configWriter;
  late MockProcessManager pm;
  late FileSystem fs;

  const cli = MockCLI.name;
  const orgAndProject = '--org o --project p';
  const name = 'name';
  const buildDir = 'build';

  /// File types from which we can read configs.
  const fileTypes = [
    ConfigFileType.pubspecYaml,
    ConfigFileType.sentryProperties,
  ];

  setUp(() {
    // override dependencies for testing
    pm = MockProcessManager();
    injector.registerSingleton<ProcessManager>(() => pm, override: true);
    fs = MemoryFileSystem.test();
    fs.directory('$buildDir/app/outputs').createSync(recursive: true);
    injector.registerSingleton<FileSystem>(() => fs, override: true);
    injector.registerSingleton<CLISetup>(() => MockCLI(), override: true);
    configWriter = ConfigWriter(fs, name);
  });

  for (final url in const ['http://127.0.0.1', null]) {
    for (var fileType in fileTypes) {
      group('url: $url', () {
        final cliEnvironment = {
          if (url != null) ...{'SENTRY_URL': url, 'SENTRY_HOST': url},
          'SENTRY_AUTH_TOKEN': 't',
          'SENTRY_FORCE_ENV_TOKEN': '1',
        };

        Future<Iterable<String>> runWith(String version, String config,
            {String? customCli}) async {
          final formattedConfig =
              ConfigFormatter.formatConfig(config, fileType, url);
          configWriter.write(version, fileType, formattedConfig);

          final exitCode = await plugin.run([]);
          expect(exitCode, 0);

          final cliToUse = customCli ?? cli;
          final commonCommands = [
            if (!Platform.isWindows && customCli == null) 'chmod +x $cliToUse',
            '$cliToUse --version'
          ];

          expect(pm.commandLog.take(commonCommands.length), commonCommands);
          // The URL and token go to the CLI through the environment.
          expect(pm.commandEnvironmentLog.skip(commonCommands.length),
              everyElement(cliEnvironment));
          return pm.commandLog.skip(commonCommands.length);
        }

        test('works with all configuration files', () async {
          const version = '1.0.0';
          final config = '''
            upload_debug_symbols: true
            upload_sources: true
            upload_source_maps: true
            legacy_web_symbolication: true
            log_level: debug
            ignore_missing: true
          ''';
          final commandLog = await runWith(version, config);
          const release = '$name@$version';

          const ll = ' --log-level debug';
          final commands = commandLog.toList();
          expect(commands, hasLength(5));
          expect(commands.take(2), [
            '$cli debug-files upload$ll $orgAndProject --include-sources --no-wait $buildDir/app/outputs',
            '$cli release create $release$ll $orgAndProject',
          ]);
          // With upload_sources, the maps are uploaded from a temporary copy
          // that embeds the Dart sources.
          final upload = commands[2].split(' ');
          expect(upload.take(3), [cli, 'sourcemap', 'upload']);
          expect(upload[3], contains('sentry_dart_plugin_web'));
          expect(upload.skip(4).join(' '),
              '--release $release --no-rewrite --no-wait$ll $orgAndProject');
          expect(commands.skip(3), [
            '$cli release set-commits $release$ll $orgAndProject --auto',
            '$cli release finalize $release$ll $orgAndProject'
          ]);
        });

        test('excludes stamped Wasm modules from direct legacy uploads',
            () async {
          final web = fs.directory('build/web')..createSync(recursive: true);
          web.childFile('main.dart.js').writeAsStringSync('app();');
          web.childFile('main.dart.wasm').writeAsBytesSync([0, 97, 115, 109]);
          web
              .childFile('main.dart.wasm.map')
              .writeAsStringSync('{"version":3}');
          final commands = await runWith('1.0.0', '''
            upload_debug_symbols: false
            upload_source_maps: true
            upload_sources: false
            legacy_web_symbolication: true
            ignore_web_source_paths: [main.dart.wasm.map]
          ''');
          final upload = commands
              .singleWhere((command) => command.contains('sourcemap upload'));
          expect(upload, contains('--ignore *.wasm'));
        });

        test('fails without args and pubspec', () async {
          final exitCode = await plugin.run([]);
          expect(exitCode, 1);
          // Invalid settings fail before sentry-cli is downloaded or run.
          expect(pm.commandLog, isEmpty);
        });

        test('defaults', () async {
          const version = '1.0.0';
          final commandLog = await runWith(version, '');
          const release = '$name@$version';

          expect(commandLog, [
            '$cli debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
            '$cli release create $release $orgAndProject',
            '$cli release set-commits $release $orgAndProject --auto',
            '$cli release finalize $release $orgAndProject'
          ]);
        });

        test('takes cli-path from binPath arg', () async {
          const version = '1.0.0';
          const customCliPath = './custom/path/sentry-local-cli';
          final config = '''
            bin_path: $customCliPath
          ''';
          final commandLog = await runWith(
            version,
            config,
            customCli: customCliPath,
          );
          const release = '$name@$version';

          expect(commandLog, [
            '$customCliPath debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
            '$customCliPath release create $release $orgAndProject',
            '$customCliPath release set-commits $release $orgAndProject --auto',
            '$customCliPath release finalize $release $orgAndProject'
          ]);
        });

        group('commits', () {
          // https://docs.sentry.io/product/cli/releases/#sentry-cli-commit-integration
          for (final value in const [
            null, // test the implicit default
            'true',
            'auto',
            'repo_name@293ea41d67225d27a8c212f901637e771d73c0f7',
            'repo_name@293ea41d67225d27a8c212f901637e771d73c0f7..1e248e5e6c24b79a5c46a2e8be12cef0e41bd58d',
          ]) {
            test(value, () async {
              const version = '1.0.0';
              final config = value == null ? '' : 'commits: $value';
              final commandLog = await runWith(version, config);
              final expectedArgs =
                  (value == null || value == 'auto' || value == 'true')
                      ? '--auto'
                      : '--commit $value';

              const release = '$name@$version';

              expect(commandLog, [
                '$cli debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
                '$cli release create $release $orgAndProject',
                '$cli release set-commits $release $orgAndProject $expectedArgs',
                '$cli release finalize $release $orgAndProject'
              ]);
            });
          }

          // if explicitly disabled
          test('false', () async {
            const version = '1.0.0';
            final commandLog = await runWith(version, 'commits: false');
            const release = '$name@$version';

            expect(commandLog, [
              '$cli debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
              '$cli release create $release $orgAndProject',
              '$cli release finalize $release $orgAndProject'
            ]);
          });
        });

        group('release', () {
          test('default from name and version', () async {
            const version = '1.0.0';
            final release = '$name@$version';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $release --no-rewrite --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $release$ll $orgAndProject --auto',
              '$cli release finalize $release$ll $orgAndProject'
            ]);
          });

          test('release from config overrides default', () async {
            const version = '1.0.0';
            final configRelease = 'fixture-configRelease';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
              release: $configRelease
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $configRelease --no-rewrite --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $configRelease$ll $orgAndProject --auto',
              '$cli release finalize $configRelease$ll $orgAndProject'
            ]);
          });
        });

        group('dist', () {
          test('read from pubspec version', () async {
            const build = '1';
            const versionWithBuild = '1.0.0+$build';
            final release = '$name@$versionWithBuild';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
            ''';
            final commandLog = await runWith(versionWithBuild, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $release --no-rewrite --dist $build --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $release$ll $orgAndProject --auto',
              '$cli release finalize $release$ll $orgAndProject'
            ]);
          });

          test('read from config release', () async {
            const version = '1.0.0';
            const build = '1';
            final configRelease = 'custom+$build';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
              release: $configRelease
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $configRelease --no-rewrite --dist $build --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $configRelease$ll $orgAndProject --auto',
              '$cli release finalize $configRelease$ll $orgAndProject'
            ]);
          });

          test('used from config and appended to release', () async {
            const version = '1.0.0';
            final configDist = 'configDist';
            final release = '$name@$version+$configDist';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
              dist: $configDist
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $release --no-rewrite --dist $configDist --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $release$ll $orgAndProject --auto',
              '$cli release finalize $release$ll $orgAndProject'
            ]);
          });

          test(
              'used from config and overriding build number from pubspec version',
              () async {
            const version = '1.0.0';
            const versionWithBuild = '$version+1';
            final configDist = 'configDist';
            final release = '$name@$version+$configDist';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
              dist: $configDist
            ''';
            final commandLog = await runWith(versionWithBuild, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $release --no-rewrite --dist $configDist --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $release$ll $orgAndProject --auto',
              '$cli release finalize $release$ll $orgAndProject'
            ]);
          });

          test('used from config but not appended to config release', () async {
            const version = '1.0.0';
            final configRelease = 'fixture-configRelease';
            final configDist = 'configDist';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
              release: $configRelease
              dist: $configDist
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $configRelease --no-rewrite --dist $configDist --no-wait$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $configRelease$ll $orgAndProject --auto',
              '$cli release finalize $configRelease$ll $orgAndProject'
            ]);
          });

          test(
              'used from config but not replacing build/dist in config release',
              () async {
            const version = '1.0.0';
            final configRelease = 'fixture-configRelease+configDist';
            final configDist = 'configDist';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              legacy_web_symbolication: true
              release: $configRelease
              dist: $configDist
              url_prefix: ~/app/
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap upload $buildDir/web --release $configRelease --no-rewrite --dist $configDist --no-wait --url-prefix ~/app/$ll $orgAndProject --ignore *.wasm',
              '$cli release set-commits $configRelease$ll $orgAndProject --auto',
              '$cli release finalize $configRelease$ll $orgAndProject'
            ]);
          });

          test('uploads debug symbols from all known paths', () async {
            const version = '1.0.0';
            final config = 'upload_debug_symbols: true';

            final outputDirectories = [
              'app/outputs',
              'app/intermediates',
              'windows/runner/Release',
              'windows/x64/runner/Release',
              'windows/arm64/runner/Release',
              'linux/x64/release/bundle',
              'linux/arm64/release/bundle',
              'macos/Build/Products/Release',
              'macos/framework/Release',
              'ios/iphoneos/Runner.app',
              'ios/Release-iphoneos',
              'ios/Release-anyrandomflavor-iphoneos',
              'ios/archive',
              'ios/framework/Release'
            ];
            for (final dir in outputDirectories) {
              fs
                  .directory(buildDir)
                  .childDirectory(dir)
                  .createSync(recursive: true);
            }

            final commandLog = await runWith(version, config);

            for (final dir in outputDirectories) {
              expect(
                  commandLog,
                  contains(
                      '$cli debug-files upload $orgAndProject --no-wait $buildDir/$dir'));
            }
          });
        });
      });
    }
  }
}

class MockProcessManager implements ProcessManager {
  final commandLog = <String>[];
  String versionOutput = '4.0.0';
  final commandEnvironmentLog = <Map<String, String>?>[];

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
      covariant Encoding? stderrEncoding = systemEncoding}) {
    return Future.value(runSync(command));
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
    return ProcessResult(
        -1, 0, command.contains('--version') ? versionOutput : null, null);
  }

  @override
  Future<Process> start(List<Object> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      ProcessStartMode mode = ProcessStartMode.normal}) {
    commandLog.add(command.join(' '));
    commandEnvironmentLog.add(environment);
    return Future.value(MockProcess());
  }
}

class MockProcess implements Process {
  @override
  Future<int> get exitCode => Future.value(0);

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    throw UnimplementedError();
  }

  @override
  int get pid => throw UnimplementedError();

  @override
  Stream<List<int>> get stderr => Stream.value([]);

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  Stream<List<int>> get stdout => Stream.value([]);
}

class MockCLI implements CLISetup {
  static const name = 'mock-cli';

  @override
  Future<String> download(
    HostPlatform platform,
    String directory,
    String cdnUrl,
    String? overrideVersion,
  ) =>
      Future.value(name);

  @override
  Future<void> check(
    HostPlatform platform,
    String path,
    String cdnUrl,
    String? overrideVersion,
  ) =>
      Future.value();
}
