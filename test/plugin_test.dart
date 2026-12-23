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
        final commonArgs =
            '${url == null ? '' : '--url http://127.0.0.1 '}--auth-token t';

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
            '$cliToUse help'
          ];

          expect(pm.commandLog.take(commonCommands.length), commonCommands);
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

          final args = '$commonArgs --log-level debug';
          expect(commandLog, [
            '$cli $args debug-files upload $orgAndProject --include-sources $buildDir/app/outputs',
            '$cli $args releases $orgAndProject new $release',
            '$cli --log-level debug sourcemaps inject $buildDir/web/file.js $orgAndProject',
            '$cli $args sourcemaps upload --release $release $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ ./ --ext dart --ignore testdir/**/*.js $orgAndProject',
            '$cli $args releases $orgAndProject set-commits $release --auto --ignore-missing',
            '$cli $args releases $orgAndProject finalize $release'
          ]);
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

          final args = '$commonArgs --log-level debug';
          expect(commandLog, [
            '$cli $args debug-files upload $orgAndProject build/app/outputs',
            '$cli $args releases $orgAndProject new $release',
            '$cli $args releases $orgAndProject set-commits $release --auto --ignore-missing',
            '$cli $args releases $orgAndProject finalize $release'
          ]);
        });

        test('fails without args and pubspec', () async {
          final exitCode = await plugin.run([]);
          expect(exitCode, 1);

          final commonCommands = [
            if (!Platform.isWindows) 'chmod +x $cli',
            '$cli help'
          ];
          expect(pm.commandLog, commonCommands);
        });

        test('defaults', () async {
          const version = '1.0.0';
          final commandLog = await runWith(version, '');
          const release = '$name@$version';

          expect(commandLog, [
            '$cli $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
            '$cli $commonArgs releases $orgAndProject new $release',
            '$cli $commonArgs releases $orgAndProject set-commits $release --auto',
            '$cli $commonArgs releases $orgAndProject finalize $release'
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
              commandLog.where((c) => c.contains('upload-proguard'));

          setUp(() {
            writeMapping(mapping, mapId);
          });

          test('uploads the mapping under the UUID of its R8 map ID', () async {
            final commandLog = await runWith(version, '');

            expect(commandLog, [
              '$cli $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $mapping',
              '$cli $commonArgs releases $orgAndProject new $release',
              '$cli $commonArgs releases $orgAndProject set-commits $release --auto',
              '$cli $commonArgs releases $orgAndProject finalize $release'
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
              '$cli $commonArgs upload-proguard $orgAndProject --uuid 072e7281-9c81-34d3-8619-c4ae24deb47b $free',
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $mapping',
            ]);
          });

          test('uploads a map ID shared by two mappings once', () async {
            const copy = '$buildDir/app/outputs/mapping/copy/mapping.txt';
            writeMapping(copy, mapId, modified: DateTime(2020));
            fs.file(mapping).setLastModifiedSync(DateTime(2026));

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), [
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $mapping',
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
            pm.failCommandsContaining = 'upload-proguard';

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), hasLength(2));
            expect(
                commandLog,
                contains(
                    '$cli $commonArgs releases $orgAndProject finalize $release'));
          });

          test('retries a shared map ID with the next mapping after a failure',
              () async {
            const copy = '$buildDir/app/outputs/mapping/copy/mapping.txt';
            writeMapping(copy, mapId, modified: DateTime(2020));
            fs.file(mapping).setLastModifiedSync(DateTime(2026));
            pm.failCommandsContaining = 'mapping/release/';

            final commandLog = await runWith(version, '');

            expect(uploads(commandLog), [
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $mapping',
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $copy',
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
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $mapping',
            ]);
            expect(
                commandLog,
                contains(
                    '$cli $commonArgs releases $orgAndProject finalize $release'));
          });

          test('uploads the mapping at proguard_mapping_path', () async {
            writeMapping('custom/mapping.txt',
                'f9245ea8f32c0d479b2e12eac7d01f87792e3464ee8d263e8a365d7651196605');
            final commandLog = await runWith(
                version, 'proguard_mapping_path: custom/mapping.txt');

            expect(uploads(commandLog), [
              '$cli $commonArgs upload-proguard $orgAndProject --uuid 072e7281-9c81-34d3-8619-c4ae24deb47b custom/mapping.txt',
            ]);
          });

          test('uploads the only mapping under proguard_uuid', () async {
            final commandLog = await runWith(version, 'proguard_uuid: $uuid');

            expect(uploads(commandLog), [
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $uuid $mapping',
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
            expect(
                commandLog,
                contains(
                    '$cli $commonArgs releases $orgAndProject new $release'));
          });

          test('uploads proguard_mapping_path under proguard_uuid', () async {
            writeMapping('custom/mapping.txt', null);
            final commandLog = await runWith(version, '''
              proguard_uuid: $uuid
              proguard_mapping_path: custom/mapping.txt
            ''');

            expect(uploads(commandLog), [
              '$cli $commonArgs upload-proguard $orgAndProject --uuid $uuid custom/mapping.txt',
            ]);
          });

          test('uploads the mapping even if upload_debug_symbols is disabled',
              () async {
            final commandLog =
                await runWith(version, 'upload_debug_symbols: false');

            expect(commandLog.first,
                '$cli $commonArgs upload-proguard $orgAndProject --uuid $mapIdUuid $mapping');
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

          group('jvm sources', () {
            // UUID.nameUUIDFromBytes('sentry-jvm-source-bundle:1bab4a8')
            const bundleId = 'ed7e3acd-1bf5-3229-9f64-3cc9929cad9e';
            const kotlinFile =
                'android/app/src/main/kotlin/io/sentry/sample/MainActivity.kt';

            Iterable<String> jvmCommands(Iterable<String> commandLog) =>
                commandLog.where((c) =>
                    c.contains('bundle-jvm') || c.contains('--type jvm'));

            setUp(() {
              fs.file(kotlinFile)
                ..createSync(recursive: true)
                ..writeAsStringSync('class MainActivity');
              // Built after the sources were written.
              writeMapping(mapping, mapId);
            });

            const freeMapping =
                '$buildDir/app/outputs/mapping/freeRelease/mapping.txt';
            const freeMapId =
                'f9245ea8f32c0d479b2e12eac7d01f87792e3464ee8d263e8a365d7651196605';
            const freeBundleId = 'f702ceeb-7534-3c3d-b3e8-2e73adb06104';

            test('is off by default', () async {
              final commandLog = await runWith(version, '');

              expect(jvmCommands(commandLog), isEmpty);
            });

            test('bundles the sources under the ID of the R8 map ID', () async {
              final commandLog = await runWith(version, 'upload_sources: true');

              final commands = jvmCommands(commandLog).toList();
              expect(commands, hasLength(2));
              expect(
                  commands[0],
                  matches(RegExp(
                      '^${RegExp.escape('$cli $commonArgs debug-files bundle-jvm $orgAndProject --output ')}'
                      r'\S+/bundles '
                      '${RegExp.escape('--debug-id $bundleId ')}'
                      r'\S+/sources$')));
              expect(
                  commands[1],
                  matches(RegExp(
                      '^${RegExp.escape('$cli $commonArgs debug-files upload $orgAndProject --type jvm ')}'
                      r'\S+/bundles$')));
              // After the mapping, before the release.
              expect(
                  commandLog.toList().indexOf(commands[0]),
                  greaterThan(commandLog
                      .toList()
                      .indexWhere((c) => c.contains('upload-proguard'))));
              expect(
                  commandLog.toList().indexOf(commands[1]),
                  lessThan(commandLog.toList().indexOf(
                      '$cli $commonArgs releases $orgAndProject new $release')));
            });

            test('stages the sources by package path and cleans up', () async {
              late List<String> staged;
              pm.onCommand = (command) {
                if (command.contains('bundle-jvm')) {
                  final dir = fs.directory(command.split(' ').last);
                  staged = dir
                      .listSync(recursive: true)
                      .whereType<File>()
                      .map((f) => fs.path.relative(f.path, from: dir.path))
                      .toList();
                }
              };

              await runWith(version, 'upload_sources: true');

              expect(
                  staged, ['src/main/kotlin/io/sentry/sample/MainActivity.kt']);
              expect(
                  fs.systemTempDirectory
                      .listSync()
                      .where((e) => e.path.contains('sentry_jvm_sources')),
                  isEmpty);
            });

            List<String> bundleIds(Iterable<String> commandLog) =>
                jvmCommands(commandLog)
                    .where((c) => c.contains('bundle-jvm'))
                    .map((c) => RegExp(r'--debug-id (\S+)').firstMatch(c)![1]!)
                    .toList();

            test('bundles every mapping, the variant built last first',
                () async {
              // R8 was UP-TO-DATE for release (a Dart-only change), so its
              // mapping is older than freeRelease's, but its APK is newer.
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 1));
              writeMapping(freeMapping, freeMapId,
                  modified: DateTime(2026, 1, 2));
              const apkDir = '$buildDir/app/outputs/apk/release';
              fs.file('$apkDir/output-metadata.json')
                ..createSync(recursive: true)
                ..writeAsStringSync('{"variantName": "release", '
                    '"elements": [{"outputFile": "app-release.apk"}]}');
              fs.file('$apkDir/app-release.apk')
                ..createSync()
                ..setLastModifiedSync(DateTime(2026, 1, 3));

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId, freeBundleId]);
              expect(
                  jvmCommands(commandLog)
                      .where((c) => c.contains('--type jvm')),
                  hasLength(2));
            });

            test('bundles a variant rebuilt with nothing changed', () async {
              // freeRelease was built, then paidRelease, then freeRelease
              // again with every Gradle task UP-TO-DATE: nothing tells that
              // it was built last, so both get their sources.
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 2));
              writeMapping(freeMapping, freeMapId,
                  modified: DateTime(2026, 1, 1));

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId, freeBundleId]);
            });

            test('skips a mapping built before its sources changed', () async {
              // Android was built, then MainActivity.kt edited and only
              // another platform built: the sources aren't the mapping's.
              writeMapping(mapping, mapId, modified: DateTime(1999));

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(jvmCommands(commandLog), isEmpty);
              expect(
                  commandLog,
                  contains(
                      '$cli $commonArgs releases $orgAndProject finalize $release'));
            });

            test('skips only the variant whose sources changed', () async {
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 1));
              writeMapping(freeMapping, freeMapId, modified: DateTime(1999));
              fs.file('android/app/src/free/kotlin/io/Config.kt')
                ..createSync(recursive: true)
                ..setLastModifiedSync(DateTime(2000));

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId]);
            });

            test('bundles a map ID once', () async {
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 2));
              writeMapping(freeMapping, mapId, modified: DateTime(2026, 1, 1));

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId]);
            });

            test('a skipped variant leaves its map ID to the next', () async {
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 2));
              writeMapping(freeMapping, mapId, modified: DateTime(2026, 1, 1));
              fs.file(
                  '$buildDir/app/intermediates/assets/release/mergeReleaseAssets/sentry-debug-meta.properties')
                ..createSync(recursive: true)
                ..writeAsStringSync('io.sentry.bundle-ids=abc');

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId]);
            });

            for (final failing in ['bundle-jvm', '--type jvm']) {
              test('a failed "$failing" leaves its map ID to the next',
                  () async {
                writeMapping(mapping, mapId, modified: DateTime(2026, 1, 2));
                writeMapping(freeMapping, mapId,
                    modified: DateTime(2026, 1, 1));
                pm.failCommandsContaining = failing;

                final commandLog =
                    await runWith(version, 'upload_sources: true');

                expect(bundleIds(commandLog), [bundleId, bundleId]);
              });
            }

            test('skips a custom mapping when flavors have sources', () async {
              const custom = 'ci/mapping.txt';
              for (final flavor in ['free', 'paid']) {
                fs
                    .file('android/app/src/$flavor/kotlin/io/Config.kt')
                    .createSync(recursive: true);
              }
              // Built after the sources were written.
              writeMapping(custom, mapId);

              final commandLog = await runWith(version,
                  'upload_sources: true\nproguard_mapping_path: $custom');

              expect(jvmCommands(commandLog), isEmpty);
            });

            test('skips a mapping without a map ID', () async {
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 1));
              writeMapping(freeMapping, null, modified: DateTime(2026, 1, 2));

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId]);
            });

            test('bundles the source sets of the mapping\'s variant', () async {
              writeMapping(mapping, mapId, modified: DateTime(2026, 1, 1));
              writeMapping(freeMapping, freeMapId,
                  modified: DateTime(2026, 1, 2));
              for (final flavor in ['free', 'paid']) {
                fs.file('android/app/src/$flavor/kotlin/io/Config.kt')
                  ..createSync(recursive: true)
                  ..writeAsStringSync(flavor);
              }
              final configs = <String, String?>{};
              pm.onCommand = (command) {
                if (command.contains('bundle-jvm')) {
                  final id =
                      RegExp(r'--debug-id (\S+)').firstMatch(command)![1]!;
                  final file = fs.file(fs.path.join(
                      command.split(' ').last, 'src/main/kotlin/io/Config.kt'));
                  configs[id] =
                      file.existsSync() ? file.readAsStringSync() : null;
                }
              };

              await runWith(version, 'upload_sources: true');

              expect(configs, {freeBundleId: 'free', bundleId: null});
            });

            group('variants sharing a map ID', () {
              const paidMapping =
                  '$buildDir/app/outputs/mapping/paidRelease/mapping.txt';
              late List<String> bundled;

              void writeSource(String path, String content) => fs.file(path)
                ..createSync(recursive: true)
                ..writeAsStringSync(content);

              setUp(() {
                for (final flavor in ['free', 'paid']) {
                  final root = 'android/app/src/$flavor/kotlin/io';
                  writeSource('$root/Config.kt', flavor);
                  writeSource('$root/Same.kt', 'same');
                }
                writeSource('android/app/src/free/kotlin/io/Free.kt', 'free');
                fs.file(mapping).deleteSync();
                // After the sources, freeRelease last.
                final now = DateTime.now();
                writeMapping(freeMapping, mapId,
                    modified: now.add(const Duration(minutes: 2)));
                writeMapping(paidMapping, mapId,
                    modified: now.add(const Duration(minutes: 1)));
                bundled = [];
                pm.onCommand = (command) {
                  if (command.contains('bundle-jvm')) {
                    bundled = fs
                        .directory(command.split(' ').last)
                        .listSync(recursive: true)
                        .whereType<File>()
                        .map((f) => fs.path.basename(f.path))
                        .toList()
                      ..sort();
                  }
                };
              });

              test('leaves out the files that differ between them', () async {
                final commandLog =
                    await runWith(version, 'upload_sources: true');

                expect(bundleIds(commandLog), [bundleId]);
                expect(bundled, ['Free.kt', 'MainActivity.kt', 'Same.kt']);
              });

              test('leaves them out when the first variant is skipped too',
                  () async {
                fs
                    .file('android/app/src/free/kotlin/io/Config.kt')
                    .setLastModifiedSync(
                        DateTime.now().add(const Duration(hours: 1)));

                final commandLog =
                    await runWith(version, 'upload_sources: true');

                expect(bundleIds(commandLog), [bundleId]);
                expect(bundled, ['MainActivity.kt', 'Same.kt']);
              });

              test('keeps the files of jvm_source_paths', () async {
                await runWith(version, '''
                  upload_sources: true
                  jvm_source_paths: [android/app/src/free/kotlin]
                ''');

                expect(bundled, ['Config.kt', 'Free.kt', 'Same.kt']);
              });

              test('keeps every file when the map IDs differ', () async {
                fs.file(paidMapping).deleteSync();
                writeMapping(paidMapping, freeMapId, modified: DateTime(1999));

                await runWith(version, 'upload_sources: true');

                expect(bundled,
                    ['Config.kt', 'Free.kt', 'MainActivity.kt', 'Same.kt']);
              });
            });

            test('uses jvm_source_paths', () async {
              fs.file('custom/src/io/Foo.java').createSync(recursive: true);
              writeMapping(mapping, mapId);
              late String bundled;
              pm.onCommand = (command) {
                if (command.contains('bundle-jvm')) {
                  bundled = fs
                      .directory(command.split(' ').last)
                      .listSync(recursive: true)
                      .whereType<File>()
                      .map((f) => fs.path.basename(f.path))
                      .join(',');
                }
              };

              await runWith(version, '''
                upload_sources: true
                jvm_source_paths: [custom/src]
              ''');

              expect(bundled, 'Foo.java');
            });

            test('a failed upload does not stop the release', () async {
              pm.failCommandsContaining = 'bundle-jvm';

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(
                  commandLog,
                  contains(
                      '$cli $commonArgs releases $orgAndProject finalize $release'));
            });

            for (final config in [
              'proguard_uuid: $uuid',
              'proguard_mapping_path: missing.txt',
            ]) {
              test('skips with config "$config"', () async {
                final commandLog =
                    await runWith(version, 'upload_sources: true\n$config');

                expect(jvmCommands(commandLog), isEmpty);
              });
            }

            test('skips without sources', () async {
              fs.directory('android').deleteSync(recursive: true);

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(jvmCommands(commandLog), isEmpty);
            });

            test('skips when the Sentry Android Gradle Plugin bundles them',
                () async {
              fs.file(
                  '$buildDir/app/intermediates/assets/release/mergeReleaseAssets/sentry-debug-meta.properties')
                ..createSync(recursive: true)
                ..writeAsStringSync('io.sentry.bundle-ids=abc');

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(jvmCommands(commandLog), isEmpty);
            });

            test(
                'skips when the app reports the ProGuard UUID of the Sentry '
                'Android Gradle Plugin', () async {
              // The SDK then never derives an ID from the R8 map ID.
              fs.file(
                  '$buildDir/app/intermediates/assets/release/mergeReleaseAssets/sentry-debug-meta.properties')
                ..createSync(recursive: true)
                ..writeAsStringSync('io.sentry.ProguardUuids=$uuid');

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(jvmCommands(commandLog), isEmpty);
            });

            test("ignores another variant's Sentry Android Gradle Plugin file",
                () async {
              fs.file(
                  '$buildDir/app/intermediates/assets/debug/mergeDebugAssets/sentry-debug-meta.properties')
                ..createSync(recursive: true)
                ..writeAsStringSync('io.sentry.bundle-ids=abc');

              final commandLog = await runWith(version, 'upload_sources: true');

              expect(bundleIds(commandLog), [bundleId]);
            });
          });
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
            '$customCliPath $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
            '$customCliPath $commonArgs releases $orgAndProject new $release',
            '$customCliPath $commonArgs releases $orgAndProject set-commits $release --auto',
            '$customCliPath $commonArgs releases $orgAndProject finalize $release'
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
                '$cli $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
                '$cli $commonArgs releases $orgAndProject new $release',
                '$cli $commonArgs releases $orgAndProject set-commits $release $expectedArgs',
                '$cli $commonArgs releases $orgAndProject finalize $release'
              ]);
            });
          }

          // if explicitly disabled
          test('false', () async {
            const version = '1.0.0';
            final commandLog = await runWith(version, 'commits: false');
            const release = '$name@$version';

            expect(commandLog, [
              '$cli $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
              '$cli $commonArgs releases $orgAndProject new $release',
              '$cli $commonArgs releases $orgAndProject finalize $release'
            ]);
          });
        });

        test('skips finalize when finalize_release is false', () async {
          const version = '1.0.0';
          final commandLog = await runWith(version, 'finalize_release: false');
          const release = '$name@$version';

          expect(commandLog, [
            '$cli $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
            '$cli $commonArgs releases $orgAndProject new $release',
            '$cli $commonArgs releases $orgAndProject set-commits $release --auto',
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
          const dartSymbolMapArgs = '--auth-token t --log-level debug ';
          final relStart =
              '$cli ${dartSymbolMapArgs}dart-symbol-map upload $orgAndProject ${mapFile.path} ';
          final absStart =
              '$cli ${dartSymbolMapArgs}dart-symbol-map upload $orgAndProject ${fs.file(mapFile.path).absolute.path} ';
          expect(
            (uploadCommand.startsWith(relStart) ||
                    uploadCommand.startsWith(absStart)) &&
                uploadCommand
                    .endsWith('$buildDir/app/outputs/app-release.symbols'),
            isTrue,
          );
          expect(uploadCommand.contains('--url'), isFalse);
          expect(
            pm.commandEnvironmentLog[uploadIndex],
            url == null ? isNull : {'SENTRY_URL': url},
          );

          // Ensure other expected commands still present
          expect(
              commandLog,
              contains(
                  '$cli $commonArgs --log-level debug debug-files upload $orgAndProject $buildDir/app/outputs'));
          expect(
              commandLog,
              contains(
                  '$cli $commonArgs --log-level debug releases $orgAndProject new $release'));
          expect(
              commandLog,
              contains(
                  '$cli $commonArgs --log-level debug releases $orgAndProject set-commits $release --auto'));
          expect(
              commandLog,
              contains(
                  '$cli $commonArgs --log-level debug releases $orgAndProject finalize $release'));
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $release',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $release $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $release --auto',
              '$cli $args releases $orgAndProject finalize $release'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $configRelease',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $configRelease $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $configRelease --auto',
              '$cli $args releases $orgAndProject finalize $configRelease'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $release',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $release --dist $build $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $release --auto',
              '$cli $args releases $orgAndProject finalize $release'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $configRelease',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $configRelease $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $configRelease --auto',
              '$cli $args releases $orgAndProject finalize $configRelease'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $release',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $release --dist $configDist $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $release --auto',
              '$cli $args releases $orgAndProject finalize $release'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $release',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $release --dist $configDist $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $release --auto',
              '$cli $args releases $orgAndProject finalize $release'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $configRelease',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $configRelease --dist $configDist $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $configRelease --auto',
              '$cli $args releases $orgAndProject finalize $configRelease'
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

            final args = commonArgs;
            expect(commandLog, [
              '$cli $args releases $orgAndProject new $configRelease',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $args sourcemaps upload --release $configRelease --dist $configDist --url-prefix ~/app/ $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $args releases $orgAndProject set-commits $configRelease --auto',
              '$cli $args releases $orgAndProject finalize $configRelease'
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
                      '$cli $commonArgs debug-files upload $orgAndProject $buildDir/$dir'));
            }

            for (final dir in alternativeOutputDirectories) {
              expect(
                  commandLog,
                  contains(
                      '$cli $commonArgs debug-files upload $orgAndProject $dir'));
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
              '$cli $commonArgs debug-files upload $orgAndProject $buildDir/$products/Profile'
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
                '$cli $commonArgs debug-files upload $orgAndProject '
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
                '$cli $commonArgs debug-files upload $orgAndProject $buildDir/app/outputs',
                '$cli $commonArgs releases $orgAndProject new $release',
                '$cli $commonArgs releases $orgAndProject set-commits $release --auto',
                '$cli $commonArgs releases $orgAndProject finalize $release',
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
              '$cli $commonArgs releases $orgAndProject new $pubspecRelease',
              '$cli sourcemaps inject build/web/file.js $orgAndProject',
              '$cli $commonArgs sourcemaps upload --release $pubspecRelease --dist 42 $buildDir/web --ext js --ext map --strip-prefix ../../Documents --strip-prefix ../../../../ --strip-prefix ../../ --strip-prefix ../ $orgAndProject',
              '$cli $commonArgs releases $orgAndProject set-commits $pubspecRelease --auto',
              '$cli $commonArgs releases $orgAndProject finalize $pubspecRelease'
            ]);
          });
        });
      });
    }
  }
}

class MockProcessManager implements ProcessManager {
  final commandLog = <String>[];
  final commandEnvironmentLog = <Map<String, String>?>[];

  /// Started commands containing this exit with code 1.
  String? failCommandsContaining;

  /// Called with each command started, before its result.
  void Function(String command)? onCommand;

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
    return ProcessResult(-1, 0, null, null);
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
    onCommand?.call(command.join(' '));
    final fail = failCommandsContaining != null &&
        command.join(' ').contains(failCommandsContaining!);
    return Future.value(MockProcess(fail ? 1 : 0));
  }
}

class MockProcess implements Process {
  final int _exitCode;

  MockProcess([this._exitCode = 0]);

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
