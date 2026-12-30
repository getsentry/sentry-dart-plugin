import 'dart:convert';
import 'dart:io';

import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:process/process.dart';
import 'package:sentry_dart_plugin/src/cli/setup.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:sentry_dart_plugin/src/v4_notices.dart';
import 'package:test/test.dart';

import 'dart_symbol_map_uploader_test.dart' as child;
import 'plugin_test.dart' show MockCLI;
import 'utils/build_output_fixtures.dart';
import 'utils/test_plugin.dart';

void main() {
  const hint =
      'For more detail, set SENTRY_LOG_LEVEL=debug and rerun the same command.';
  final plugin = createTestPlugin();
  late FileSystem fs;
  late child.MockProcessManager processes;
  late _Capture output;
  late _Capture errors;

  Future<int> run({String? level, List<String> options = const []}) =>
      IOOverrides.runZoned(
        () => plugin.run([
          if (level != null) '--sentry-define=log_level=$level',
          ...options.map((value) => '--sentry-define=$value'),
        ]),
        stdout: () => output,
        stderr: () => errors,
      );

  setUp(() {
    fs = MemoryFileSystem.test();
    fs.file('pubspec.yaml').writeAsStringSync('''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  upload_debug_symbols: false
  upload_source_maps: true
  commits: false
  finalize_release: true
''');
    fs.file('build/web/app.js').createSync(recursive: true);
    processes = child.MockProcessManager();
    injector.registerSingleton<ProcessManager>(() => processes, override: true);
    injector.registerSingleton<FileSystem>(() => fs, override: true);
    injector.registerSingleton<CLISetup>(() => MockCLI(), override: true);
    output = _Capture();
    errors = _Capture();
  });

  for (final define in [false, true]) {
    test(
        'passes the ${define ? 'define' : 'file'} token only via the child environment',
        () async {
      final token = define ? 'define-secret' : 'fixture-secret';
      expect(
          await run(level: 'debug', options: [
            if (define) 'auth_token=$token',
            'commits=auto',
          ]),
          0);

      final authenticated = <String>[];
      for (var i = 0; i < processes.commandLog.length; i++) {
        final command = processes.commandLog[i];
        final environment = processes.environmentLog[i];
        if (command.contains(' releases ') || command.contains(' upload ')) {
          expect(environment, {'SENTRY_AUTH_TOKEN': token});
          authenticated.add(command);
        } else {
          expect(environment, isNull);
        }
      }
      expect(
          authenticated,
          containsAll([
            contains(' new '),
            contains(' set-commits '),
            contains(' finalize '),
            contains(' sourcemaps upload '),
          ]));
      final text = [...processes.commandLog, ...output.lines, ...errors.lines]
          .join('\n');
      expect(text, isNot(contains('--auth-token')));
      expect(text, isNot(contains('fixture-secret')));
      expect(text, isNot(contains('define-secret')));
    });
  }

  test('keeps credentials out of launch errors and debug output', () async {
    processes.handleStart = (args) async {
      throw ProcessException(
          args.first.toString(),
          args.skip(1).cast<String>().toList(),
          'cannot start with fixture-secret');
    };
    expect(await run(level: 'debug'), 1);
    expect(errors.lines.single, contains('cannot start with [REDACTED]'));
    final text =
        [...processes.commandLog, ...output.lines, ...errors.lines].join('\n');
    expect(text, isNot(contains('fixture-secret')));
    expect(text, isNot(contains('--auth-token')));
  });

  test('reports a missing pubspec once per run and still validates settings',
      () async {
    fs.file('pubspec.yaml').deleteSync();
    for (var i = 0; i < 2; i++) {
      errors.lines.clear();
      expect(await run(options: ['project=']), 1);
      expect(
          errors.lines
              .where((line) => line.startsWith('Error: Pubspec not found:')),
          hasLength(1));
      expect(errors.lines, anyElement(contains('Project is empty')));
    }
  });

  test('keeps earlier debug symbol results when a later path fails', () async {
    fs.directory('build/app/outputs').createSync(recursive: true);
    fs.directory('build/app/intermediates').createSync(recursive: true);
    processes.handleStart = (args) async => args.last == 'build/app/outputs'
        ? child.MockProcess(0,
            stdoutText: '> Uploaded 1 missing debug information file')
        : child.MockProcess(17, stderrText: 'error: rejected');
    expect(await run(options: ['upload_debug_symbols=true']), 17);
    expect(
        output.lines, contains('Debug symbols (build/app/outputs): uploaded.'));
    expect(errors.lines.first, contains('build/app/intermediates'));
    expect(errors.lines.first, contains('rejected'));
    expect(errors.lines.join(), isNot(contains('Debug symbols skipped')));
  });

  test('reports when sentry-cli found no commits to associate', () async {
    processes.handleStart = (args) async => args.contains('set-commits')
        ? child.MockProcess(0,
            stdoutText: 'No commits found. Leaving release alone. '
                'If you believe there should be some, change commits range or initial depth and try again.')
        : child.MockProcess(0);
    expect(await run(options: ['commits=auto']), 0);
    expect(output.lines, contains('No new commits to associate.'));
    expect(output.lines, isNot(contains('Commit association completed.')));
    expect(output.lines.last, 'Release finalized: demo@1.0.0');
  });

  group('release from build outputs', () {
    const mobile = ['upload_source_maps=false', 'upload_proguard=false'];

    test('uses the release of the build outputs without a warning', () async {
      BuildOutputFixtures(fs).appBundle(manifest: bundleManifest());
      expect(await run(level: 'info', options: mobile), 0);
      expect(output.lines,
          contains('Sentry release com.example.shop@1.2.0+42 (org/project)'));
      expect(
          output.lines,
          contains('Release detected from '
              'build/app/outputs/bundle/release/app-release.aab.'));
      expect(errors.lines, isEmpty);
      expect(output.lines.last, 'Release finalized: com.example.shop@1.2.0+42');
    });

    test('warns once and keeps the previous release when outputs disagree',
        () async {
      final outputs = BuildOutputFixtures(fs);
      outputs.appBundle(manifest: bundleManifest());
      outputs.app(infoPlist: xmlInfoPlist(bundleId: 'com.example.shop.ios'));
      expect(await run(options: mobile), 0);
      expect(errors.lines, [
        'Warning: Release not detected from the Android or iOS build outputs: '
            'the build outputs report different releases: '
            'com.example.shop@1.2.0+42 (build/app/outputs/bundle/release/app-release.aab), '
            'com.example.shop.ios@1.2.0+42 (build/ios/iphoneos/Runner.app). '
            "Using demo@1.0.0. To change it, set 'release' or SENTRY_RELEASE "
            'to the release the app reports.'
      ]);
      expect(output.lines.first, 'Sentry release demo@1.0.0 (org/project)');
      expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
    });

    for (final hasOtherBuild in [false, true]) {
      test(
          'warns once for a Gradle APK without metadata '
          '${hasOtherBuild ? "alongside a valid build" : "on its own"}',
          () async {
        if (hasOtherBuild) BuildOutputFixtures(fs).apk();
        const apk =
            'build/app/outputs/apk/staging/release/app-staging-release.apk';
        fs.file(apk).createSync(recursive: true);

        expect(await run(options: mobile), 0);
        expect(errors.lines.single,
            contains('$apk: not listed in output-metadata.json'));
        expect(
            output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
      });
    }

    test('warns once and continues when build outputs cannot be listed',
        () async {
      final failing = MemoryFileSystem.test(opHandle: (context, operation) {
        if (context.endsWith('app/outputs/apk') &&
            operation == FileSystemOp.exists) {
          throw const FileSystemException('Directory listing failed',
              'build/app/outputs/apk', OSError('Permission denied', 13));
        }
      });
      failing
          .file('pubspec.yaml')
          .writeAsStringSync(fs.file('pubspec.yaml').readAsStringSync());
      injector.registerSingleton<FileSystem>(() => failing, override: true);
      expect(await run(options: mobile), 0);
      expect(errors.lines, [
        'Warning: Release not detected from the Android or iOS build outputs: '
            'build/app/outputs/apk: Permission denied. Using demo@1.0.0. '
            "To change it, set 'release' or SENTRY_RELEASE to the release the "
            'app reports.'
      ]);
      expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
    });

    test('shows where the release comes from at debug level', () async {
      BuildOutputFixtures(fs).app();
      expect(await run(level: 'debug', options: mobile), 0);
      expect(output.lines,
          contains('  release = "com.example.shop@1.2.0+42" (build outputs)'));
      expect(output.lines, contains('  dist = "42" (build outputs)'));
    });
  });

  for (final legacy in [false, true]) {
    test('describes a scripts-only bundle once (legacy: $legacy)', () async {
      fs.file('build/web/app.js').writeAsStringSync('console.log(42);');
      String warning(String path) =>
          '  - warning: could not determine a source map reference '
          '(Could not auto-detect referenced sourcemap for $path)';
      processes.handleStart = (args) async {
        if (args.contains('inject')) {
          return child.MockProcess(0, stdoutText: warning('build/web/app.js'));
        }
        if (args.contains('upload')) {
          return child.MockProcess(0,
              stdoutText: [
                '> Uploaded files to Sentry',
                'Source Map Upload Report',
                '  Scripts',
                '    ~/site/app.js (no sourcemap found)',
                warning('~/site/app.js'),
              ].join('\n'));
        }
        return child.MockProcess(0);
      };
      expect(
          await run(options: [
            'url_prefix=~/site',
            'legacy_web_symbolication=$legacy'
          ]),
          0);
      expect(
          output.lines,
          contains(
              'Web scripts (build/web): uploaded. No source maps in the upload. '
              'For Flutter, rebuild with flutter build web --source-maps.'));
      expect(errors.lines, [
        'Warning: $v4LegacyWebSymbolication',
        legacy
            ? 'Warning: No source map reference found for ~/site/app.js.'
            : 'Warning: No source map reference found for build/web/app.js.',
      ]);
      expect(
          output.lines.last, 'Release finalized with 2 warnings: demo@1.0.0');
    });
  }

  for (final mapEntry in [
    '    ~/app.js (embedded sourcemap, debug id 123)',
    '  Source Maps\n    ~/bundle.map',
  ]) {
    test('recognizes bundled source maps in the report: $mapEntry', () async {
      processes.handleStart = (args) async => args.contains('upload')
          ? child.MockProcess(0,
              stdoutText: [
                '> Nothing to upload, all files are on the server',
                'Source Map Upload Report',
                '  Scripts',
                mapEntry,
              ].join('\n'))
          : child.MockProcess(0);
      expect(await run(), 0);
      expect(output.lines,
          contains('Web source maps (build/web): already on the server.'));
      expect(errors.lines, isEmpty);
    });
  }

  test('explains an empty default native build without raising a warning',
      () async {
    fs.file('pubspec.yaml').writeAsStringSync('''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  commits: false
  finalize_release: true
''');
    expect(await run(), 0);
    expect(
        output.lines,
        anyElement(allOf(
            contains('Debug symbols skipped'), contains('symbols_path'))));
    expect(errors.lines, isEmpty);
    expect(output.lines.last, 'Release finalized: demo@1.0.0');
  });

  test('explains why an explicitly configured Dart map was skipped', () async {
    expect(await run(options: ['dart_symbol_map_path=artifacts/map.json']), 0);
    expect(
        errors.lines.single,
        allOf(
            contains('artifacts/map.json'), contains('upload_debug_symbols')));
    expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
    expect(processes.commandLog.join(), isNot(contains('dart-symbol-map')));
  });

  test('does not detect a Dart map when upload_debug_symbols is false',
      () async {
    fs.file('build/app/obfuscation.map.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('["MaterialApp", "ex"]');
    fs.file('symbols/map.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('["Scaffold", "ey"]');
    expect(await run(level: 'info', options: ['symbols_path=symbols']), 0);
    expect(errors.lines, isEmpty);
    expect(output.lines, contains('Debug symbol uploads disabled.'));
    expect(output.lines.join(), isNot(contains('Auto-detected')));
    expect(processes.commandLog.join(), isNot(contains('dart-symbol-map')));
  });

  test('uploads an auto-detected Dart map and logs its path', () async {
    fs.file('symbols/app.android-arm64.symbols').createSync(recursive: true);
    fs.file('build/app/obfuscation.map.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('["MaterialApp", "ex"]');
    expect(
        await run(level: 'info', options: [
          'upload_debug_symbols=true',
          'symbols_path=symbols',
        ]),
        0);
    final mapPath = fs.file('build/app/obfuscation.map.json').absolute.path;
    final symbols = fs.file('symbols/app.android-arm64.symbols').absolute.path;
    expect(output.lines,
        contains("Auto-detected Dart obfuscation map at '$mapPath'."));
    expect(
        processes.commandLog,
        contains(allOf(contains('dart-symbol-map upload'),
            endsWith('$mapPath $symbols'))));
  });

  test('warns about a scripts-only upload even when the CLI gives no warning',
      () async {
    processes.handleStart = (args) async => args.contains('upload')
        ? child.MockProcess(0,
            stdoutText: '> Uploaded files to Sentry\n'
                'Source Map Upload Report\n  Scripts\n    ~/app.js (sourcemap at missing.map)')
        : child.MockProcess(0);
    expect(await run(level: 'warn'), 0);
    expect(
        errors.lines.single,
        allOf(contains('Web scripts (build/web): uploaded.'),
            contains('flutter build web --source-maps')));
    expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
  });

  for (final entry in {
    'sentry: private-value': 'sentry must be a YAML mapping',
    'sentry:\n  upload_source_maps: "private-value"':
        'sentry.upload_source_maps must be true or false',
    '- private-value': 'pubspec.yaml must be a YAML mapping',
  }.entries) {
    test('reports invalid YAML configuration: ${entry.value}', () async {
      fs.file('pubspec.yaml').writeAsStringSync(entry.key);
      expect(await run(), 1);
      expect(errors.lines.single, contains(entry.value));
      expect(errors.lines.single, isNot(contains('private-value')));
      expect(output.lines, isEmpty);
      expect(processes.commandLog, isEmpty);
    });
  }

  for (final count in [1, 2]) {
    test('reports a fresh native upload of $count debug files', () async {
      fs.directory('build/app/outputs').createSync(recursive: true);
      processes.handleStart = (args) async => args.contains('debug-files')
          ? child.MockProcess(0,
              stdoutText: '> Uploaded $count missing debug '
                  'information ${count == 1 ? 'file' : 'files'}')
          : child.MockProcess(0);
      expect(await run(options: ['upload_debug_symbols=true']), 0);
      expect(output.lines,
          contains('Debug symbols (build/app/outputs): uploaded.'));
    });
  }

  for (final level in [null, 'error', 'warn', 'info', 'debug', 'trace']) {
    test('clean web upload at ${level ?? "default"} level', () async {
      expect(await run(level: level), 0);
      expect(errors.lines, isEmpty);
      expect(output.lines, contains('Web source maps (build/web): completed.'));
      expect(output.lines.last, 'Release finalized: demo@1.0.0');
      if (level == null || level == 'error' || level == 'warn') {
        expect(output.lines, [
          'Sentry release demo@1.0.0 (org/project)',
          'Web source maps (build/web): completed.',
          'Release finalized: demo@1.0.0',
        ]);
      }
      expect(output.lines.join(), isNot(contains('fixture-secret')));
      expect(output.lines.join(), isNot(matches(r'[\r\x1b]')));
      expect(output.lines.any((line) => line.startsWith('Running ')),
          level == 'debug' || level == 'trace');
    });
  }

  for (final level in [null, 'info', 'debug']) {
    test('config overrides and provenance at ${level ?? "default"}', () async {
      fs.file('sentry.properties').writeAsStringSync('release=file-release\n');
      expect(
          await run(level: level, options: [
            'release=cli-release',
            'auth_token=replacement-secret',
          ]),
          0);
      final text = output.lines.join('\n');
      expect(text, contains('Sentry release cli-release'));
      expect(
          text.contains(
              'release: "cli-release" from --sentry-define overrides "file-release" from sentry.properties.'),
          level != null);
      expect(text.contains('Resolved configuration:'), level == 'debug');
      expect(text.contains('  auth_token = [REDACTED] (--sentry-define)'),
          level == 'debug');
      expect(text, isNot(contains('replacement-secret')));
      expect(text, isNot(contains('fixture-secret')));
      expect(errors.lines, isEmpty);
    });
  }

  test('only suppresses missing-reference warnings for confirmed empty inputs',
      () async {
    fs.file('lib/empty.dart').createSync(recursive: true);
    fs.file('lib/blank.dart').writeAsStringSync(' \n');
    fs.file('lib/code.dart').writeAsStringSync('void main() {}');
    fs.file('build/web/lib/code.dart').createSync(recursive: true);
    final messages = ['empty', 'blank', 'code', 'unknown'].map((name) =>
        '  - warning: could not determine a source map reference (Could not auto-detect referenced sourcemap for ~/site/lib/$name.dart)');
    processes.handleStart = (args) async => args.contains('upload')
        ? child.MockProcess(0, stdoutText: messages.join('\n'))
        : child.MockProcess(0);
    expect(
        await run(
            level: 'debug',
            options: ['upload_sources=true', 'url_prefix=~/site']),
        0);
    expect(errors.lines, hasLength(2));
    expect(errors.lines.first, contains('code.dart'));
    expect(errors.lines.last, contains('unknown.dart'));
    expect(output.lines.last, contains('with 2 warnings'));
  });

  for (final entry in {
    '> Uploaded files to Sentry': 'uploaded',
    '> Nothing to upload, all files are on the server': 'already on the server',
  }.entries) {
    test('web upload reports ${entry.value} at default verbosity', () async {
      processes.handleStart = (args) async => args.contains('upload')
          ? child.MockProcess(0,
              stdoutText:
                  '${entry.key}\n> File upload complete (processing pending on server)\n')
          : child.MockProcess(0);
      expect(await run(), 0);
      expect(output.lines,
          contains('Web source maps (build/web): ${entry.value}.'));
      expect(errors.lines, isEmpty);
    });
  }

  test('missing web inputs warn once and release finalization still runs',
      () async {
    expect(await run(options: ['web_build_path=missing']), 0);
    expect(errors.lines, [
      'Warning: Web source maps skipped: build/missing (directory does not exist). '
          'Build the web app first, or check build_path and web_build_path.'
    ]);
    expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
    expect(output.lines.join(), isNot(contains('submitted')));
    output.lines.clear();
    errors.lines.clear();
    expect(await run(level: 'error', options: ['web_build_path=missing']), 0);
    expect(errors.lines, isEmpty);
    expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
  });

  test(
      'fatal upload drains diagnostics, preserves exit code and skips finalization',
      () async {
    processes.handleStart = (args) async => args.contains('upload')
        ? child.MockProcess(17,
            stderrText: 'error: denied fixture-secret',
            stderrDelay: const Duration(milliseconds: 10))
        : child.MockProcess(0);
    expect(await run(level: 'error'), 17);
    expect(output.lines, ['Sentry release demo@1.0.0 (org/project)']);
    expect(
        errors.lines.first,
        contains(
            'Upload web source maps from build/web failed (sentry-cli exit 17).\n  denied [REDACTED]'));
    expect(processes.commandLog.join(), isNot(contains('finalize')));
  });

  for (final level in [null, 'error', 'warn', 'info', 'debug', 'trace']) {
    test('keeps the child cause on stderr at ${level ?? "default"}', () async {
      processes.handleStart = (args) async => args.contains('upload')
          ? child.MockProcess(19,
              stdoutText: 'error: API request failed\nCaused by:\n'
                  '    Invalid project token\n'
                  '${List.filled(12, "> processing").join("\n")}',
              stderrText: '  DEBUG   skipping update check')
          : child.MockProcess(0);
      expect(await run(level: level), 19);
      expect(errors.lines, [
        'Error: Upload web source maps from build/web failed (sentry-cli exit 19).\n'
            '  Invalid project token',
        if (level != 'debug' && level != 'trace') hint,
      ]);
    });
  }

  for (final entry in {
    '': 'sentry-cli provided no error details.',
    'invalid artifact': 'invalid artifact',
  }.entries) {
    test('reports a CLI failure with stderr ${jsonEncode(entry.key)}',
        () async {
      processes.handleStart = (args) async => args.contains('upload')
          ? child.MockProcess(23, stderrText: entry.key)
          : child.MockProcess(0);
      expect(await run(), 23);
      expect(errors.lines, [
        'Error: Upload web source maps from build/web failed (sentry-cli exit 23).\n  ${entry.value}',
        hint,
      ]);
    });
  }

  test('redacts URL credentials in both debug commands and child errors',
      () async {
    const url =
        "https://example:it's-a-fake-password@sentry.example/path?key=fake-signature";
    processes.handleStart = (args) async => args.contains('upload')
        ? child.MockProcess(1,
            stderrText:
                '  DEBUG   > GET /path?key=fake-signature HTTP/1.1\nerror: rejected $url')
        : child.MockProcess(0);
    expect(
        await run(level: 'debug', options: ['url=$url', 'web_build_path=web']),
        1);
    expect(
        output.lines, contains('  web_build_path = "web" (--sentry-define)'));
    expect(processes.commandLog.join(' '), contains(url));
    final text = [...output.lines, ...errors.lines].join('\n');
    expect(text, isNot(contains('fake-password')));
    expect(text, isNot(contains('fake-signature')));
    expect(errors.lines.single, contains('sentry.example/path'));
  });

  test(
      'an empty native search root reports one skip, including when the CLI succeeds',
      () async {
    fs.directory('build/app/outputs').createSync(recursive: true);
    processes.handleStart = (args) async => args.contains('debug-files')
        ? child.MockProcess(0,
            stdoutText:
                '> Found 0 debug information files\n> No debug information files found\n')
        : child.MockProcess(0);
    expect(await run(options: ['upload_debug_symbols=true']), 0);
    expect(
        errors.lines.single,
        startsWith('Warning: Debug symbols skipped: sentry-cli found no debug '
            'information files in build/app/outputs.'));
    expect(output.lines.join(), isNot(contains('Debug symbols (')));
  });

  test('failed optional map does not mark the map as submitted', () async {
    fs.file('symbols/app.android-arm64.symbols').createSync(recursive: true);
    fs.file('map.json').writeAsStringSync('[]');
    processes.handleStart = (args) async {
      if (args.contains('dart-symbol-map')) {
        return child.MockProcess(1, stderrText: 'error: invalid map');
      }
      if (args.contains('--json')) {
        return child.MockProcess(0,
            stdoutText: '{"variants":[{"debug_id":"123"}]}');
      }
      return child.MockProcess(0);
    };
    expect(
        await run(options: [
          'upload_debug_symbols=true',
          'symbols_path=symbols',
          'dart_symbol_map_path=map.json'
        ]),
        0);
    expect(errors.lines.join(), contains('invalid map'));
    expect(errors.lines.last, hint);
    expect(output.lines.last, contains('with 1 failed upload'));
    expect(output.lines.join(), isNot(contains('Dart obfuscation map (')));
    errors.lines.clear();
    final mapFixture = processes.handleStart!;
    processes.handleStart = (args) async => args.contains('finalize')
        ? child.MockProcess(1, stderrText: 'error: denied')
        : await mapFixture(args);
    expect(
        await run(options: [
          'upload_debug_symbols=true',
          'symbols_path=symbols',
          'dart_symbol_map_path=map.json',
        ]),
        1);
    expect(errors.lines.join(), contains('invalid map'));
    expect(errors.lines.join(), contains('denied'));
    expect(errors.lines.where((line) => line == hint), hasLength(1));
  });

  for (final level in [null, 'warn', 'info', 'debug']) {
    test(
        'reports a sentry-cli WARN log record once without its timestamp '
        'at ${level ?? "default"}', () async {
      processes.handleStart = (args) async => args.contains('upload')
          ? child.MockProcess(0,
              stdoutText: '> Uploaded files to Sentry',
              stderrText: '  WARN    2026-12-01 10:00:00.123456789 +01:00 '
                  'Source map is too large')
          : child.MockProcess(0);
      expect(await run(level: level), 0);
      expect(errors.lines, ['Warning: Source map is too large']);
      if (level != 'warn') {
        expect(output.lines.last, contains('with 1 warning'));
      }
    });
  }

  test('an empty symbols_path does not count as requesting debug symbols',
      () async {
    fs.file('pubspec.yaml').writeAsStringSync('''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  symbols_path: ''
  commits: false
  finalize_release: true
''');
    expect(await run(), 0);
    expect(errors.lines, isEmpty);
    expect(await run(level: 'info'), 0);
    expect(output.lines,
        anyElement(startsWith('Debug symbols skipped: no inputs found')));
  });

  test('keeps startup warnings when log_level is invalid', () async {
    fs.file('pubspec.yaml').writeAsStringSync('''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  upload_native_symbols: false
''');
    expect(await run(level: 'verbose'), 2);
    expect(errors.lines, [
      'Warning: `upload_native_symbols` is removed in v4. '
          'Rename it to `upload_debug_symbols` (same value).',
      'Warning: $v4FinalizeRelease',
      'Error: Invalid log_level. Use error, warn, info, debug, or trace.',
    ]);
  });

  test('reports uploaded obfuscation maps when a later upload fails', () async {
    fs.file('symbols/app.android-arm.symbols').createSync(recursive: true);
    fs.file('symbols/app.android-arm64.symbols').createSync(recursive: true);
    fs.file('map.json').writeAsStringSync('[]');
    var mapUploads = 0;
    processes.handleStart = (args) async {
      if (args.contains('dart-symbol-map')) {
        return ++mapUploads == 1
            ? child.MockProcess(0)
            : child.MockProcess(1, stderrText: 'error: invalid map');
      }
      if (args.contains('--json')) {
        return child.MockProcess(0,
            stdoutText: '{"variants":[{"debug_id":"123"}]}');
      }
      return child.MockProcess(0);
    };
    expect(
        await run(options: [
          'upload_debug_symbols=true',
          'symbols_path=symbols',
          'dart_symbol_map_path=map.json'
        ]),
        0);
    expect(mapUploads, 2);
    expect(output.lines,
        contains('Dart obfuscation map (1 debug file): completed.'));
    expect(errors.lines.join(), contains('invalid map'));
    expect(output.lines.last, contains('with 1 failed upload'));
  });

  for (final level in [null, 'error', 'warn']) {
    test(
        'surfaces a sentry-cli ERROR log record from a successful run '
        'at ${level ?? "default"}', () async {
      processes.handleStart = (args) async => args.contains('upload')
          ? child.MockProcess(0,
              stdoutText: '> Uploaded files to Sentry',
              stderrText: '  ERROR   2026-12-01 10:00:00.123456789 +01:00 '
                  'Chunk upload failed for app.js.map')
          : child.MockProcess(0);
      expect(await run(level: level), 0);
      expect(errors.lines, [
        if (level != 'error') 'Warning: Chunk upload failed for app.js.map'
      ]);
      expect(output.lines.last, 'Release finalized with 1 warning: demo@1.0.0');
    });
  }

  test(
      'reports a sentry-cli ERROR log record of a failed run only as the cause',
      () async {
    processes.handleStart = (args) async => args.contains('upload')
        ? child.MockProcess(1,
            stderrText: '  ERROR   2026-12-01 10:00:00.123456789 +01:00 '
                'Chunk upload failed for app.js.map')
        : child.MockProcess(0);
    expect(await run(), 1);
    expect(errors.lines, [
      'Error: Upload web source maps from build/web failed (sentry-cli exit 1).\n'
          '  Chunk upload failed for app.js.map',
      hint,
    ]);
  });

  for (final entry in {
    'a failed check':
        child.MockProcess(3, stderrText: 'error: unsupported file'),
    'missing variants': child.MockProcess(0, stdoutText: '{"variants":[]}'),
  }.entries) {
    test('explains an unresolved debug ID after ${entry.key} in one warning',
        () async {
      fs.file('symbols/app.android-arm64.symbols').createSync(recursive: true);
      fs.file('map.json').writeAsStringSync('[]');
      processes.handleStart = (args) async =>
          args.contains('--json') ? entry.value : child.MockProcess(0);
      expect(
          await run(options: [
            'upload_debug_symbols=true',
            'symbols_path=symbols',
            'dart_symbol_map_path=map.json'
          ]),
          0);
      final debugIdWarnings =
          errors.lines.where((line) => line.contains('debug ID')).toList();
      expect(debugIdWarnings, hasLength(1));
      expect(
          debugIdWarnings.single,
          allOf(
              startsWith('Warning: Could not resolve debug ID for '),
              contains('symbols/app.android-arm64.symbols: '),
              contains(entry.key == 'a failed check'
                  ? 'unsupported file'
                  : 'no debug ID in sentry-cli output'),
              endsWith('Uploading the obfuscation map without it.')));
    });
  }

  test(
      'recognizes child report warnings split across chunks and keeps diagnostic streams neutral',
      () async {
    processes.handleStart = (args) async =>
        args.contains('upload') ? _SplitOutput() : child.MockProcess(0);
    expect(await run(level: 'debug'), 0);
    expect(errors.lines, ['Warning: missing reference in app.js']);
    expect(output.lines, contains('  INFO    detail from sentry-cli'));
    expect(output.lines, contains('  Authorization: [REDACTED]'));
    expect(output.lines.join(), isNot(contains('abcdef')));
  });

  group('v4 notices', () {
    const base = '''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  upload_debug_symbols: false
  upload_source_maps: true
''';
    const explicitRelease = '  finalize_release: true\n  commits: auto\n';
    // For keys that upload_debug_symbols in base would otherwise shadow.
    final bareBase = base.replaceFirst('  upload_debug_symbols: false\n', '');

    String warning(String message) => 'Warning: $message';

    final removedKeys = {
      'upload_native_symbols':
          v4RenamedKey('upload_native_symbols', 'upload_debug_symbols'),
      'include_native_sources':
          v4RenamedKey('include_native_sources', 'upload_sources'),
      'legacy_web_symbolication': v4LegacyWebSymbolication,
      'ignore_missing': v4IgnoreMissing,
    };

    for (final entry in removedKeys.entries) {
      final key = entry.key;
      test('warns about $key in pubspec.yaml', () async {
        fs
            .file('pubspec.yaml')
            .writeAsStringSync('$bareBase$explicitRelease  $key: false\n');
        expect(await run(), 0);
        expect(errors.lines, [warning(entry.value)]);
        expect(output.lines.last, contains('with 1 warning'));
      });

      test('warns about $key in sentry.properties', () async {
        // pubspec.yaml wins over sentry.properties, so leave the key unset.
        fs.file('pubspec.yaml').writeAsStringSync('$bareBase$explicitRelease');
        fs.file('sentry.properties').writeAsStringSync('$key=false\n');
        expect(await run(), 0);
        expect(errors.lines, [warning(entry.value)]);
      });

      test('warns about $key in --sentry-define', () async {
        fs.file('pubspec.yaml').writeAsStringSync('$base$explicitRelease');
        expect(await run(options: ['$key=false']), 0);
        expect(errors.lines, [warning(entry.value)]);
      });
    }

    for (final alias in {
      'upload_native_symbols': 'upload_debug_symbols',
      'include_native_sources': 'upload_sources',
    }.entries) {
      final message =
          warning(v4RenamedKey(alias.key, alias.value, replacementSet: true));

      test(
          'tells users to drop ${alias.key} when ${alias.value} is also '
          'in --sentry-define', () async {
        fs.file('pubspec.yaml').writeAsStringSync('$base$explicitRelease');
        expect(await run(options: ['${alias.value}=false']), 0);
        final commands = [...processes.commandLog];
        processes.commandLog.clear();
        expect(
            await run(options: ['${alias.value}=false', '${alias.key}=true']),
            0);
        expect(errors.lines, [message]);
        expect(processes.commandLog, commands);
      });

      test(
          'tells users to drop ${alias.key} when ${alias.value} is also '
          'in pubspec.yaml', () async {
        final pubspec = '$bareBase$explicitRelease  ${alias.value}: false\n';
        fs.file('pubspec.yaml').writeAsStringSync(pubspec);
        expect(await run(), 0);
        final commands = [...processes.commandLog];
        processes.commandLog.clear();
        fs
            .file('pubspec.yaml')
            .writeAsStringSync('$pubspec  ${alias.key}: true\n');
        expect(await run(), 0);
        expect(errors.lines, [message]);
        expect(processes.commandLog, commands);
      });
    }

    test('warns about removed keys whatever their value', () async {
      fs.file('pubspec.yaml').writeAsStringSync('$base$explicitRelease');
      expect(
          await run(options: [
            'legacy_web_symbolication=false',
            'ignore_missing=',
          ]),
          0);
      expect(errors.lines, [
        warning(v4LegacyWebSymbolication),
        warning(v4IgnoreMissing),
      ]);
    });

    for (final entry in {
      'pubspec.yaml': () => fs
          .file('pubspec.yaml')
          .writeAsStringSync('$base$explicitRelease  log_level: OFF\n'),
      'sentry.properties': () {
        fs.file('pubspec.yaml').writeAsStringSync('$base$explicitRelease');
        fs.file('sentry.properties').writeAsStringSync('log_level=off\n');
      },
    }.entries) {
      test('warns about log_level: off in ${entry.key} at that level',
          () async {
        entry.value();
        expect(await run(), 0);
        expect(errors.lines, [warning(v4LogLevelOff)]);
      });
    }

    test('warns about log_level: off in --sentry-define at that level',
        () async {
      fs.file('pubspec.yaml').writeAsStringSync('$base$explicitRelease');
      expect(await run(level: 'Off'), 0);
      expect(errors.lines, [warning(v4LogLevelOff)]);
    });

    test('shows every v4 warning at log_level error', () async {
      fs
          .file('pubspec.yaml')
          .writeAsStringSync('$bareBase  upload_native_symbols: false\n');
      expect(await run(level: 'error'), 0);
      expect(errors.lines, [
        warning(v4RenamedKey('upload_native_symbols', 'upload_debug_symbols')),
        warning(v4FinalizeRelease),
      ]);
    });

    for (final commits in ['', 'auto', 'false']) {
      test(
          'warns about implicit finalization with commits ${commits.isEmpty ? 'unset' : commits}',
          () async {
        final config = commits.isEmpty ? base : '$base  commits: $commits\n';
        fs.file('pubspec.yaml').writeAsStringSync(config);
        expect(await run(), 0);
        expect(errors.lines, [
          'Warning: In v4, the plugin will no longer finalize releases by default. '
              'Set `finalize_release: true` to keep finalizing releases at build time.',
        ]);
        expect(output.lines.last, contains('with 1 warning'));
      });
    }

    for (final value in [true, false]) {
      test('no notice for explicit finalize_release: $value with commits unset',
          () async {
        fs
            .file('pubspec.yaml')
            .writeAsStringSync('$base  finalize_release: $value\n');
        expect(await run(), 0);
        expect(errors.lines, isEmpty);
      });
    }

    test('respects finalize_release from sentry.properties', () async {
      fs.file('pubspec.yaml').writeAsStringSync(base);
      fs
          .file('sentry.properties')
          .writeAsStringSync('finalize_release=false\n');
      expect(await run(), 0);
      expect(errors.lines, isEmpty);
    });

    test('respects finalize_release from --sentry-define', () async {
      fs.file('pubspec.yaml').writeAsStringSync(base);
      expect(await run(options: ['finalize_release=true']), 0);
      expect(errors.lines, isEmpty);
    });

    test('leaves the exit code and commands unchanged', () async {
      // The exit code followed by every sentry-cli command that ran.
      Future<List<Object>> commandsFor(String pubspec,
          {List<String> options = const []}) async {
        processes.commandLog.clear();
        errors.lines.clear();
        fs.file('pubspec.yaml').writeAsStringSync(pubspec);
        final code = await run(options: options);
        return [code, ...processes.commandLog];
      }

      final warned = await commandsFor('''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  upload_native_symbols: false
  include_native_sources: true
  upload_source_maps: true
  legacy_web_symbolication: false
  ignore_missing: false
''', options: ['upload_native_symbols=false']);
      expect(errors.lines, hasLength(6));
      final quiet = await commandsFor('''
name: demo
version: 1.0.0
sentry:
  org: org
  project: project
  auth_token: fixture-secret
  upload_debug_symbols: false
  upload_sources: true
  upload_source_maps: true
  finalize_release: true
  commits: auto
''', options: ['upload_debug_symbols=false']);
      expect(errors.lines, isEmpty);
      expect(warned, quiet);
      expect(warned.first, 0);
      expect(warned.join('\n'), contains('set-commits'));
      expect(warned.join('\n'), contains('finalize'));
    });

    test('still passes log_level: off to sentry-cli', () async {
      fs.file('pubspec.yaml').writeAsStringSync('$base$explicitRelease');
      expect(await run(level: 'off'), 0);
      final cliCommands =
          processes.commandLog.where((command) => command.contains('--org'));
      expect(cliCommands, hasLength(5));
      expect(cliCommands, everyElement(contains('--log-level off')));
      expect(errors.lines, [warning(v4LogLevelOff)]);
    });
  });
}

class _SplitOutput extends child.MockProcess {
  _SplitOutput()
      : super(0,
            stderrText:
                '  INFO    detail from sentry-cli\n  Authorization: Bearer abcdef***\n');
  @override
  Stream<List<int>> get stdout => Stream.fromIterable([
        '   - warn',
        'ing: missing reference in app.js\r',
        '\n'
      ].map(utf8.encode));
}

class _Capture implements Stdout {
  final lines = <String>[];
  @override
  bool get hasTerminal => false;
  @override
  bool get supportsAnsiEscapes => false;
  @override
  void writeln([Object? obj = '']) => lines.add(obj.toString());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
