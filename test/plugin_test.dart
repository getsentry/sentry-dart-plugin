import 'dart:convert';
import 'dart:io';

import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:process/process.dart';
import 'package:sentry_dart_plugin/sentry_dart_plugin.dart';
import 'package:sentry_dart_plugin/src/cli/host_platform.dart';
import 'package:sentry_dart_plugin/src/cli/setup.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:test/test.dart';

import 'utils/config_file_type.dart';
import 'utils/config_formatter.dart';
import 'utils/build_output_fixtures.dart';
import 'utils/config_writer.dart';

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

  void createJsFilesForTesting() {
    // create a temp dir that has the fake js files that we use to inject
    // the debug id into
    fs.directory('$buildDir/web').createSync(recursive: true);
    fs.file('$buildDir/web/file.js').createSync();
    fs.file('$buildDir/web/file.js.map').writeAsStringSync('''{
  "mappings": "AAAAA,SAASC,cAAc,WAAWC, ...",
  "sources": ["../../lib/something.dart", "../lib/foo.dart", "../../../../lib/main.dart", "../../Documents/flutter/packages/flutter/lib/src/widgets/icon_data.dart"],
  "sourcesContent": ["document.querySelector('button')"],
  "names": ["document","querySelector"],
  "version": 3,
  "file": "example.min.js.map"
}''');
  }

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
          // The URL and token go to the CLI through the environment. Only
          // `debug-files check` runs offline and gets none.
          for (var i = commonCommands.length; i < pm.commandLog.length; i++) {
            expect(
              pm.commandEnvironmentLog[i],
              pm.commandLog[i].contains(' debug-files check ')
                  ? isNull
                  : cliEnvironment,
              reason: pm.commandLog[i],
            );
          }
          return pm.commandLog.skip(commonCommands.length);
        }

        setUp(() {
          createJsFilesForTesting();
        });
        test('works with all configuration files', () async {
          const version = '1.0.0';
          final config = '''
            upload_debug_symbols: true
            upload_sources: true
            upload_source_maps: true
            log_level: debug
            ignore_missing: true
            ignore_web_source_paths: [testdir/**/*.js]
          ''';
          final commandLog = await runWith(version, config);
          const release = '$name@$version';

          const ll = ' --log-level debug';
          final commands = commandLog.toList();
          expect(commands, hasLength(6));
          expect(commands.take(3), [
            '$cli debug-files upload$ll $orgAndProject --include-sources --no-wait $buildDir/app/outputs',
            '$cli release create $release$ll $orgAndProject',
            '$cli sourcemap inject $buildDir/web --ignore testdir/**/*.js$ll',
          ]);
          // With upload_sources, the maps are uploaded from a temporary copy
          // that embeds the Dart sources.
          final upload = commands[3].split(' ');
          expect(upload.take(3), [cli, 'sourcemap', 'upload']);
          expect(upload[3], contains('sentry_dart_plugin_web'));
          expect(upload.skip(4).join(' '),
              '--release $release --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ --ignore testdir/**/*.js$ll $orgAndProject');
          expect(commands.skip(4), [
            '$cli release set-commits $release$ll $orgAndProject --auto',
            '$cli release finalize $release$ll $orgAndProject'
          ]);
        });

        test('embeds Dart sources into the uploaded source maps', () async {
          // Referenced as `../lib/foo.dart` by the map.
          fs.file('lib/foo.dart')
            ..createSync(recursive: true)
            ..writeAsStringSync('void main() {}');
          String? uploadedMap;
          pm.onStart = (command) {
            if (command.contains('upload') && command.contains('sourcemap')) {
              final dir = fs.directory(command[3] as String);
              uploadedMap = dir.childFile('file.js.map').readAsStringSync();
              expect(dir.childFile('file.js').existsSync(), isTrue);
            }
          };

          await runWith('1.0.0', '''
            upload_debug_symbols: false
            upload_sources: true
            upload_source_maps: true
          ''');

          final sourceMap = jsonDecode(uploadedMap!) as Map<String, dynamic>;
          expect(sourceMap['sourcesContent'], [
            "document.querySelector('button')",
            'void main() {}',
            null,
            null,
          ]);
          // The build output stays unchanged and the copy is deleted.
          expect(fs.file('$buildDir/web/file.js.map').readAsStringSync(),
              isNot(contains('void main')));
          expect(
              fs.systemTempDirectory
                  .listSync()
                  .where((e) => e.path.contains('sentry_dart_plugin_web')),
              isEmpty);
        });

        group('Flutter Wasm', () {
          const id = '846271d5-c3b9-4435-b3b7-c268c8f59e6b';
          const config = '''
            upload_debug_symbols: false
            upload_sources: true
            upload_source_maps: true
          ''';
          late File loader;
          late File wasm;

          setUp(() {
            final web = fs.directory('build/web');
            wasm = web.childFile('main.dart.wasm')
              ..writeAsBytesSync([0, 97, 115, 109]);
            web
                .childFile('main.dart.wasm.map')
                .writeAsStringSync('{"version":3}');
            loader = web.childFile('main.dart.mjs')
              ..writeAsStringSync('export {};');
            pm.stdoutFor = (command) => command.contains('check')
                ? '{"objects":[{"debugId":"$id"}]}'
                : '';
          });

          test(
              'registers the injected ID once and stages both files without JS',
              () async {
            fs.file('build/web/file.js').deleteSync();
            fs.file('build/web/file.js.map').deleteSync();
            var uploads = 0;
            pm.onStart = (command) {
              if (command.contains('upload') && command.contains('sourcemap')) {
                final dir = fs.directory(command[3] as String);
                expect(dir.childFile('main.dart.wasm').readAsBytesSync(),
                    wasm.readAsBytesSync());
                expect(dir.childFile('main.dart.wasm.map').readAsStringSync(),
                    '{"version":3}');
                uploads++;
              }
            };

            final commands = (await runWith('1.0.0', config)).toList();
            expect(
                commands,
                containsAllInOrder([
                  '$cli sourcemap inject build/web',
                  '$cli debug-files check --json ${wasm.path}',
                ]));
            final registered = loader.readAsStringSync();
            expect(registered, startsWith('export {};'));
            expect(registered,
                contains('globalThis._sentryDartWasmDebugId = "$id"'));
            expect(await plugin.run([]), 0);
            expect(loader.readAsStringSync(), registered);
            expect(uploads, 2);
          });

          test('preserves JS uploads when the Wasm map is ignored', () async {
            final commands = await runWith('1.0.0', '''
              upload_debug_symbols: false
              upload_source_maps: true
              upload_sources: false
              ignore_web_source_paths: [main*.wasm.map]
            ''');
            for (final operation in ['inject', 'upload']) {
              final command = commands
                  .singleWhere((c) => c.contains('sourcemap $operation'));
              expect(command, contains('--ignore main.dart.wasm'));
            }
            expect(
                commands.any((c) => c.contains('debug-files check')), isFalse);
            expect(loader.readAsStringSync(), 'export {};');
          });

          test('does not inject malformed identifiers into executable code',
              () async {
            pm.stdoutFor = (_) => '{"objects":[{"debugId":"not-a-uuid"}]}';
            await runWith('1.0.0', config);
            expect(loader.readAsStringSync(), 'export {};');
          });
        });

        test('ignores sourcemaps upload if no js files found', () async {
          const version = '1.0.0';
          final config = '''
            upload_source_maps: true
            web_build_path: not/existing
            log_level: debug
            ignore_missing: true
          ''';
          final commandLog = await runWith(version, config);
          const release = '$name@$version';

          const ll = ' --log-level debug';
          expect(commandLog, [
            '$cli debug-files upload$ll $orgAndProject --no-wait build/app/outputs',
            '$cli release create $release$ll $orgAndProject',
            '$cli release set-commits $release$ll $orgAndProject --auto',
            '$cli release finalize $release$ll $orgAndProject'
          ]);
        });

        test('fails without args and pubspec', () async {
          final exitCode = await plugin.run([]);
          expect(exitCode, 1);
          // Invalid settings fail before sentry-cli is downloaded or run.
          expect(pm.commandLog, isEmpty);
        });

        group('fails without Sentry CLI v4', () {
          Future<void> expectFailure(String config) async {
            configWriter.write('1.0.0', fileType,
                ConfigFormatter.formatConfig(config, fileType, url));
            expect(await plugin.run([]), 1);
            expect(pm.commandLog.where((c) => c.contains('upload')), isEmpty);
          }

          for (final output in const [
            'sentry-cli 3.8.2',
            'sentry, version 25.8.0',
          ]) {
            test("when '--version' prints '$output'", () async {
              pm.versionOutput = output;
              await expectFailure('upload_debug_symbols: true');
            });
          }

          test('when sentry_cli_version is older than 4.0.0', () async {
            await expectFailure('''
              upload_debug_symbols: true
              sentry_cli_version: 3.8.2
            ''');
          });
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

        group('proguard', () {
          const uuid = 'c9fb2840-1f9c-4f08-81fe-6880753f345b';
          const mapping = '$buildDir/app/outputs/mapping/release/mapping.txt';
          const mapId = '1bab4a8';
          // UUID.nameUUIDFromBytes('1bab4a8'.getBytes())
          const mapIdUuid = '6b578c6e-74aa-3dc4-88ce-0d13d6802d5b';
          const version = '1.0.0';
          const release = '$name@$version';

          void writeMapping(String path, String? id, {DateTime? modified}) {
            final file = fs.file(path)
              ..createSync(recursive: true)
              ..writeAsStringSync([
                '# compiler: R8',
                if (id != null) '# pg_map_id: $id',
                'com.example.Foo -> a.a:',
              ].join('\n'));
            if (modified != null) {
              file.setLastModifiedSync(modified);
            }
          }

          Iterable<String> uploads(Iterable<String> commandLog) =>
              commandLog.where((c) => c.contains('proguard upload'));

          setUp(() {
            writeMapping(mapping, mapId);
          });

          test('uploads the mapping under the UUID of its R8 map ID', () async {
            final commandLog = await runWith(version, '');

            expect(commandLog, [
              '$cli debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
              '$cli proguard upload $orgAndProject --uuid $mapIdUuid $mapping',
              '$cli release create $release $orgAndProject',
              '$cli release set-commits $release $orgAndProject --auto',
              '$cli release finalize $release $orgAndProject'
            ]);
          });

          test('uploads every variant under its own map ID', () async {
            const free =
                '$buildDir/app/outputs/mapping/freeRelease/mapping.txt';
            writeMapping(free,
                'f9245ea8f32c0d479b2e12eac7d01f87792e3464ee8d263e8a365d7651196605',
                modified: DateTime(2026, 1, 2));
            fs.file(mapping).setLastModifiedSync(DateTime(2026, 1, 1));

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid 072e7281-9c81-34d3-8619-c4ae24deb47b $free',
              '$cli proguard upload $orgAndProject --uuid $mapIdUuid $mapping',
            ]);
          });

          test('uploads a map ID shared by two mappings once', () async {
            const copy = '$buildDir/app/outputs/mapping/copy/mapping.txt';
            writeMapping(copy, mapId, modified: DateTime(2020));
            fs.file(mapping).setLastModifiedSync(DateTime(2026));

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid $mapIdUuid $mapping',
            ]);
          });

          test('skips a mapping without a map ID', () async {
            writeMapping(mapping, null);

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), isEmpty);
          });

          test(
              'a failed upload does not stop the other mappings or the release',
              () async {
            const free =
                '$buildDir/app/outputs/mapping/freeRelease/mapping.txt';
            writeMapping(free,
                'f9245ea8f32c0d479b2e12eac7d01f87792e3464ee8d263e8a365d7651196605',
                modified: DateTime(2026, 1, 2));
            fs.file(mapping).setLastModifiedSync(DateTime(2026, 1, 1));
            pm.failCommandsContaining = 'proguard upload';

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), hasLength(2));
            expect(commandLog,
                contains('$cli release finalize $release $orgAndProject'));
          });

          test('retries a shared map ID with the next mapping after a failure',
              () async {
            const copy = '$buildDir/app/outputs/mapping/copy/mapping.txt';
            writeMapping(copy, mapId, modified: DateTime(2020));
            fs.file(mapping).setLastModifiedSync(DateTime(2026));
            pm.failCommandsContaining = 'mapping/release/';

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid $mapIdUuid $mapping',
              '$cli proguard upload $orgAndProject --uuid $mapIdUuid $copy',
            ]);
          });

          test('skips a mapping that is not text and uploads the others',
              () async {
            const broken = '$buildDir/app/outputs/mapping/broken/mapping.txt';
            fs.file(broken)
              ..createSync(recursive: true)
              ..writeAsBytesSync(
                  [0x23, 0x20, 0xff, 0xfe, 0x0a]); // '# ' + invalid UTF-8
            fs.file(broken).setLastModifiedSync(DateTime(2026, 1, 2));
            fs.file(mapping).setLastModifiedSync(DateTime(2026, 1, 1));

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid $mapIdUuid $mapping',
            ]);
            expect(commandLog,
                contains('$cli release finalize $release $orgAndProject'));
          });

          test('uploads the mapping at proguard_mapping_path', () async {
            writeMapping('custom/mapping.txt',
                'f9245ea8f32c0d479b2e12eac7d01f87792e3464ee8d263e8a365d7651196605');
            final commandLog = await runWith(
                version, 'proguard_mapping_path: custom/mapping.txt');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid 072e7281-9c81-34d3-8619-c4ae24deb47b custom/mapping.txt',
            ]);
          });

          test('uploads the only mapping under proguard_uuid', () async {
            final commandLog = await runWith(version, 'proguard_uuid: $uuid');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid $uuid $mapping',
            ]);
          });

          test('skips proguard_uuid when several mappings are found', () async {
            const free =
                '$buildDir/app/outputs/mapping/freeRelease/mapping.txt';
            writeMapping(free, null, modified: DateTime(2026, 1, 2));
            fs.file(mapping).setLastModifiedSync(DateTime(2026, 1, 1));

            final commandLog = await runWith(version, 'proguard_uuid: $uuid');

            expect(uploads(commandLog), isEmpty);
            // The release is still created.
            expect(commandLog,
                contains('$cli release create $release $orgAndProject'));
          });

          test('uploads proguard_mapping_path under proguard_uuid', () async {
            writeMapping('custom/mapping.txt', null);
            final commandLog = await runWith(version, '''
              proguard_uuid: $uuid
              proguard_mapping_path: custom/mapping.txt
            ''');

            expect(uploads(commandLog), [
              '$cli proguard upload $orgAndProject --uuid $uuid custom/mapping.txt',
            ]);
          });

          test('uploads the mapping even if upload_debug_symbols is disabled',
              () async {
            final commandLog =
                await runWith(version, 'upload_debug_symbols: false');

            expect(commandLog.first,
                '$cli proguard upload $orgAndProject --uuid $mapIdUuid $mapping');
          });

          for (final config in [
            'proguard_uuid: not-a-uuid',
            'upload_proguard: false',
            'proguard_uuid: $uuid\nupload_proguard: false',
          ]) {
            test('skips the upload with config "$config"', () async {
              final commandLog = await runWith(version, config);

              expect(uploads(commandLog), isEmpty);
            });
          }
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

        test('skips finalize when finalize_release is false', () async {
          const version = '1.0.0';
          final commandLog = await runWith(version, 'finalize_release: false');
          const release = '$name@$version';

          expect(commandLog, [
            '$cli debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
            '$cli release create $release $orgAndProject',
            '$cli release set-commits $release $orgAndProject --auto',
          ]);
        });

        test('emits dart-symbol-map upload command', () async {
          const version = '1.0.0';
          // Create Android symbols and a fake Dart symbol map
          final androidSymbolsDir = fs.directory('$buildDir/app/outputs')
            ..createSync(recursive: true);
          fs
              .file('${androidSymbolsDir.path}/app-release.symbols')
              .writeAsStringSync('fake');
          final mapFile = fs.file('obfuscation.map.json')
            ..writeAsStringSync('[]');
          const debugId = '29267f0e-9516-7c5b-7f53-a9d491e125f2';
          pm.stdoutFor = (command) => command.contains('check')
              ? jsonEncode({
                  'objects': [
                    {'debugId': debugId}
                  ]
                })
              : '';

          final config = '''
            upload_debug_symbols: true
            log_level: debug
            dart_symbol_map_path: ${mapFile.path}
          ''';

          final commandLog = await runWith(version, config);
          const release = '$name@$version';

          final uploadIndex = pm.commandLog.indexWhere(
            (e) => e.contains('dart-symbol-map upload '),
          );
          expect(uploadIndex, isNonNegative);
          final uploadCommand = pm.commandLog[uploadIndex];
          const uploadArgs =
              'dart-symbol-map upload --debug-id $debugId --log-level debug $orgAndProject';
          expect(
            [
              '$cli $uploadArgs ${mapFile.path}',
              '$cli $uploadArgs ${fs.file(mapFile.path).absolute.path}',
            ],
            contains(uploadCommand),
          );
          expect(pm.commandEnvironmentLog[uploadIndex], cliEnvironment);

          // Ensure other expected commands still present
          expect(
              commandLog,
              contains(
                  '$cli debug-files upload --log-level debug $orgAndProject --no-wait $buildDir/app/outputs'));
          expect(
              commandLog,
              contains(
                  '$cli release create $release --log-level debug $orgAndProject'));
          expect(
              commandLog,
              contains(
                  '$cli release set-commits $release --log-level debug $orgAndProject --auto'));
          expect(
              commandLog,
              contains(
                  '$cli release finalize $release --log-level debug $orgAndProject'));
        });

        group('release', () {
          test('default from name and version', () async {
            const version = '1.0.0';
            final release = '$name@$version';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $release --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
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
              release: $configRelease
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $configRelease --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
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
            ''';
            final commandLog = await runWith(versionWithBuild, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $release --dist $build --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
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
              release: $configRelease
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $configRelease --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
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
              dist: $configDist
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $release --dist $configDist --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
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
              dist: $configDist
            ''';
            final commandLog = await runWith(versionWithBuild, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $release$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $release --dist $configDist --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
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
              release: $configRelease
              dist: $configDist
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $configRelease --dist $configDist --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
              '$cli release set-commits $configRelease$ll $orgAndProject --auto',
              '$cli release finalize $configRelease$ll $orgAndProject'
            ]);
          });

          test(
              'used from config but not replacing build/dist in config release',
              () async {
            createJsFilesForTesting();

            const version = '1.0.0';
            final configRelease = 'fixture-configRelease+configDist';
            final configDist = 'configDist';

            final config = '''
              upload_debug_symbols: false
              upload_source_maps: true
              release: $configRelease
              dist: $configDist
              url_prefix: ~/app/
            ''';
            final commandLog = await runWith(version, config);

            const ll = '';
            expect(commandLog, [
              '$cli release create $configRelease$ll $orgAndProject',
              '$cli sourcemap inject $buildDir/web$ll',
              '$cli sourcemap upload $buildDir/web --release $configRelease --dist $configDist --no-wait --url-prefix ~/app/ --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../$ll $orgAndProject',
              '$cli release set-commits $configRelease$ll $orgAndProject --auto',
              '$cli release finalize $configRelease$ll $orgAndProject'
            ]);
          });

          test('uploads debug symbols from all known paths', () async {
            const version = '1.0.0';
            final config = 'upload_debug_symbols: true';

            // Default output directories in build/
            final outputDirectories = [
              'app/outputs',
              'app/intermediates',
              'windows/runner/Release',
              'windows/x64/runner/Release',
              'windows/arm64/runner/Release',
              'linux/x64/release/bundle',
              'linux/arm64/release/bundle',
              'macos/Build/Products/Release',
              'macos/Build/Products/Release-anyrandomflavor',
              'macos/Build/Products/Profile',
              'macos/Build/Products/Profile-anyrandomflavor',
              'macos/framework/Release',
              'macos/framework/Release-anyrandomflavor',
              'macos/framework/Profile',
              'macos/framework/Profile-anyrandomflavor',
              'ios/iphoneos/Runner.app',
              'ios/Release-iphoneos',
              'ios/Release-anyrandomflavor-iphoneos',
              'ios/Profile-iphoneos',
              'ios/Profile-anyrandomflavor-iphoneos',
              'ios/archive',
              'ios/framework/Release',
              'ios/framework/Release-anyrandomflavor',
              'ios/framework/Profile',
              'ios/framework/Profile-anyrandomflavor',
            ];
            // Alternative output directories from 'root'
            final alternativeOutputDirectories = ['ios/build'];
            for (final dir in outputDirectories) {
              fs
                  .directory(buildDir)
                  .childDirectory(dir)
                  .createSync(recursive: true);
            }
            for (final dir in alternativeOutputDirectories) {
              fs.directory(dir).createSync(recursive: true);
            }

            final commandLog = await runWith(version, config);

            for (final dir in outputDirectories) {
              expect(
                  commandLog,
                  contains(
                      '$cli debug-files upload $orgAndProject --no-wait $buildDir/$dir'));
            }

            for (final dir in alternativeOutputDirectories) {
              expect(
                  commandLog,
                  contains(
                      '$cli debug-files upload $orgAndProject --no-wait $dir'));
            }
          });

          test('uploads a macOS Profile-only build once', () async {
            fs.directory('$buildDir/app').deleteSync(recursive: true);
            const products = 'macos/Build/Products';
            fs
                .directory('$buildDir/$products/Profile/App.framework.dSYM')
                .createSync(recursive: true);

            final commandLog =
                await runWith('1.0.0', 'upload_debug_symbols: true');

            expect(commandLog.where((c) => c.contains('debug-files upload')), [
              '$cli debug-files upload $orgAndProject --no-wait $buildDir/$products/Profile'
            ]);
          });

          test('skips simulator slices in iOS xcframeworks', () async {
            fs.directory('$buildDir/app').deleteSync(recursive: true);
            const frameworks = '$buildDir/ios/framework';
            for (final mode in ['Release', 'Profile']) {
              for (final xcframework in ['App', 'Flutter']) {
                for (final slice in [
                  '_CodeSignature',
                  'ios-arm64',
                  'ios-arm64_x86_64-simulator',
                ]) {
                  fs
                      .directory(
                          '$frameworks/$mode/$xcframework.xcframework/$slice')
                      .createSync(recursive: true);
                }
                fs
                    .file(
                        '$frameworks/$mode/$xcframework.xcframework/Info.plist')
                    .createSync();
              }
            }

            final commandLog =
                await runWith('1.0.0', 'upload_debug_symbols: true');

            String upload(String mode) =>
                '$cli debug-files upload $orgAndProject --no-wait '
                '$frameworks/$mode/App.xcframework/ios-arm64 '
                '$frameworks/$mode/Flutter.xcframework/ios-arm64';
            expect(commandLog.where((c) => c.contains('debug-files upload')),
                unorderedEquals([upload('Release'), upload('Profile')]));
          });

          test('ignores Apple Debug and simulator builds', () async {
            fs.directory('$buildDir/app').deleteSync(recursive: true);
            for (final dir in [
              'macos/Build/Products/Debug',
              'macos/framework/Debug',
              'ios/Debug-iphoneos',
              'ios/Profile-iphonesimulator',
              'ios/framework/Debug',
            ]) {
              fs
                  .directory('$buildDir/$dir/App.framework.dSYM')
                  .createSync(recursive: true);
            }

            final commandLog =
                await runWith('1.0.0', 'upload_debug_symbols: true');

            expect(commandLog.where((c) => c.contains('debug-files upload')),
                isEmpty);
          });
        });

        group('release from build outputs', () {
          late BuildOutputFixtures outputs;
          const pubspecVersion = '1.2.0+42';
          const pubspecRelease = '$name@$pubspecVersion';

          List<String> releaseCommands(String release) => [
                '$cli debug-files upload $orgAndProject --no-wait $buildDir/app/outputs',
                '$cli release create $release $orgAndProject',
                '$cli release set-commits $release $orgAndProject --auto',
                '$cli release finalize $release $orgAndProject',
              ];

          setUp(() {
            outputs = BuildOutputFixtures(fs);
          });

          test('is used for every release command', () async {
            // flutter build appbundle --build-name=2.0.0 --build-number=56
            outputs.appBundle(
                manifest:
                    bundleManifest(versionName: '2.0.0', versionCode: 56));
            final commandLog = await runWith(pubspecVersion, '');
            expect(commandLog, releaseCommands('com.example.shop@2.0.0+56'));
          });

          test('does not replace a configured release', () async {
            outputs.appBundle(manifest: bundleManifest());
            final commandLog =
                await runWith(pubspecVersion, 'release: custom@1.0.0');
            expect(commandLog, releaseCommands('custom@1.0.0'));
          });

          test('keeps the previous release name with a configured name',
              () async {
            outputs.appBundle(manifest: bundleManifest());
            final commandLog = await runWith(pubspecVersion, 'name: $name');
            expect(commandLog, releaseCommands(pubspecRelease));
          });

          test('keeps the previous release with a configured name and version',
              () async {
            outputs.appBundle(
                manifest:
                    bundleManifest(versionName: '2.0.0', versionCode: 56));
            final commandLog = await runWith(
                pubspecVersion, 'name: $name\nversion: $pubspecVersion');
            expect(commandLog, releaseCommands(pubspecRelease));
          });

          test('falls back to the previous release when outputs disagree',
              () async {
            outputs.appBundle(manifest: bundleManifest());
            outputs.appBundle(
                variant: 'stagingRelease',
                manifest: bundleManifest(package: 'com.example.shop.staging'));
            final commandLog = await runWith(pubspecVersion, '');
            expect(commandLog, releaseCommands(pubspecRelease));
          });

          test('keeps the previous release for web source maps', () async {
            outputs.appBundle(manifest: bundleManifest());
            final commandLog = await runWith(pubspecVersion, '''
              upload_debug_symbols: false
              upload_source_maps: true
            ''');
            expect(commandLog, [
              '$cli release create $pubspecRelease $orgAndProject',
              '$cli sourcemap inject $buildDir/web',
              '$cli sourcemap upload $buildDir/web --release $pubspecRelease --dist 42 --no-wait --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli release set-commits $pubspecRelease $orgAndProject --auto',
              '$cli release finalize $pubspecRelease $orgAndProject'
            ]);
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
  void Function(List<Object> command)? onStart;
  String Function(List<Object> command)? stdoutFor;

  /// Started commands containing this exit with code 1.
  String? failCommandsContaining;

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
    commandEnvironmentLog.add(
        environment == null ? null : Map<String, String>.from(environment));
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
    commandEnvironmentLog.add(
        environment == null ? null : Map<String, String>.from(environment));
    onStart?.call(command);
    final fail = failCommandsContaining != null &&
        command.join(' ').contains(failCommandsContaining!);
    return Future.value(
        MockProcess(stdoutFor?.call(command) ?? '', fail ? 1 : 0));
  }
}

class MockProcess implements Process {
  final String stdoutText;
  final int _exitCode;

  MockProcess(this.stdoutText, [this._exitCode = 0]);

  @override
  Future<int> get exitCode => Future.value(_exitCode);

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
  Stream<List<int>> get stdout => Stream.value(utf8.encode(stdoutText));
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
