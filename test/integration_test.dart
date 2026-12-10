@Tags(['integration'])
library integration_test;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:sentry_dart_plugin/src/proguard/proguard_mapping.dart';
import 'package:test/test.dart';

const appName = 'testapp';
const _serverReadyLine = 'INTEGRATION_SERVER_READY';
late final String serverUri;

// Platforms to be tested are either coming from the CI env var or
// we test everything that is possible to test on this machine.
final testPlatforms = Platform.environment.containsKey('TEST_PLATFORM')
    ? [Platform.environment['TEST_PLATFORM']!]
    : [
        'apk',
        'appbundle',
        if (Platform.isMacOS) 'macos',
        if (Platform.isMacOS) 'macos-framework',
        if (Platform.isMacOS) 'ios',
        if (Platform.isMacOS) 'ios-framework',
        if (Platform.isMacOS) 'ipa',
        if (Platform.isWindows) 'windows',
        if (Platform.isLinux) 'linux',
        'web',
        'web-legacy'
      ];

// NOTE: Don't run/debug this main(), it likely won't work.
// You can use main() in `sentry_native_test.dart`.
void main() async {
  serverUri = 'http://127.0.0.1:${await _serverPort}';
  final repoRootDir = Directory.current.path.endsWith('/test')
      ? Directory.current.parent
      : Directory.current;
  final tempDir = Directory('${repoRootDir.path}/temp');

  late Process testServer;
  late Future<Iterable<String>> Function() stopServer;
  setUp(() async {
    // Start a dummy Sentry server that would listen to CLI requests.
    // Also, we collect the output so that we can check it in tests.
    // Note: we're using the python dummy sever because it was already available.
    // If we wanted, we could do all this in plain dart in the future.
    testServer = await Process.start(
      'python3',
      ['-u', 'test-server.py', serverUri],
      workingDirectory: '${repoRootDir.path}/test',
    );

    // capture & forward streams
    final collector = _ProcessStreamCollector(testServer);
    await _waitForServerReady(testServer.exitCode, collector);

    stopServer = () async {
      await http.get(Uri.parse('$serverUri/STOP'));
      expect(await testServer.exitCode.timeout(const Duration(seconds: 5)), 0);
      final serverOutput = (await collector.output)
          .toString()
          .split(RegExp('\r?\n'))
          .where((v) => v.isNotEmpty);
      return serverOutput;
    };
  });

  uploadedDebugSymbols(Iterable<String> serverOutput) =>
      Map.fromEntries(serverOutput
          .skipWhile((v) => v != 'Upload stats:')
          .skip(1)
          .map((v) => v.trim())
          .map((v) {
        final pair = v.split(':');
        return MapEntry(
            pair[0], int.parse(pair[1].replaceFirst(' count=', '')));
      }));

  tearDown(() async {
    testServer.kill(ProcessSignal.sigkill);
  });

  for (var platform in testPlatforms) {
    test(platform, () async {
      final appDir = await _prepareTestApp(tempDir, platform);
      final pluginOutput = await _runPlugin(appDir);
      final serverOutput = await stopServer();
      final debugSymbols = uploadedDebugSymbols(serverOutput).keys;

      switch (platform) {
        case 'apk':
        case 'appbundle':
          expect(
              debugSymbols,
              containsAll([
                'app.android-arm.symbols',
                'app.android-arm64.symbols',
                'app.android-x64.symbols',
                'libflutter.so'
              ]));
          expect(debugSymbols, anyElement(matches(RegExp('^(lib)?app.so\$'))));
          // Release builds are minified by R8, so the mapping must be found
          // and uploaded under the UUID of the R8 map ID in its header.
          final mapping = File(
              '${appDir.path}/build/app/outputs/mapping/release/mapping.txt');
          final mapId = RegExp(r'^# pg_map_id: ([0-9a-f]+)$', multiLine: true)
              .firstMatch(await mapping.readAsString())!
              .group(1)!;
          expect(debugSymbols,
              contains('/proguard/${proguardUuidFromMapId(mapId)}.txt'));
          break;
        case 'ios':
        case 'ipa':
          expect(debugSymbols, containsAll(['App', 'Flutter', 'Runner']));
          break;
        case 'ios-framework':
          expect(debugSymbols, containsAll(['App', 'Flutter']));
          break;
        case 'macos':
          expect(debugSymbols, containsAll(['App', 'FlutterMacOS', appName]));
          break;
        case 'macos-framework':
          expect(debugSymbols, containsAll(['App', 'FlutterMacOS']));
          break;
        case 'windows':
          expect(
              debugSymbols,
              containsAll([
                'app.so',
                'app.windows-x64.symbols',
                'flutter_windows.dll',
                'flutter_windows.dll.pdb',
              ]));
          break;
        case 'linux':
          expect(
              debugSymbols,
              containsAll([
                'app.linux-x64.symbols',
                'libapp.so',
                'libflutter_linux_gtk.so',
              ]));
          break;
        case 'web':
          expect(
              serverOutput,
              anyElement(contains(
                  'POST /api/0/organizations/sentry-sdks/artifactbundle/assemble/')));
          // `sentry sourcemap inject` prints each file with its debug id.
          expect(pluginOutput, anyElement(contains('main.dart.js → ')));
          break;
        case 'web-legacy':
          expect(pluginOutput, isNot(anyElement(contains('main.dart.js → '))));
          expect(
              serverOutput,
              anyElement(contains(
                  'POST /api/0/organizations/sentry-sdks/artifactbundle/assemble/')));
          expect(pluginOutput,
              anyElement(startsWith('Web source maps (build/web): ')));
          break;
        default:
          fail('Platform "$platform" missing from tests');
      }

      // Ensure that when a map is present we exercise the dart-symbol-map path for supported platforms.
      if (platform == 'ios' ||
          platform == 'ipa' ||
          platform == 'apk' ||
          platform == 'appbundle') {
        final hasSummary =
            pluginOutput.any((e) => e.contains('Dart obfuscation map ('));
        expect(debugSymbols, contains('obfuscation.map.json'));
        expect(hasSummary, isTrue,
            reason: 'Dart symbol map upload summary not found');
      }
    }, timeout: Timeout(const Duration(minutes: 5)));
  }
}

/// Runs [command] with command's stdout and stderr being forwrarded to
/// test runner's respective streams. It buffers stdout and returns it.
///
/// Returns [_CommandResult] with exitCode and stdout as a single sting
Future<Iterable<String>> _exec(String executable, List<String> arguments,
    {String? cwd}) async {
  print(
      'executing "$executable ${arguments.join(' ')}"${cwd != null ? ' in $cwd' : ''}');
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: cwd,
    runInShell: true,
  );

  final collector = _ProcessStreamCollector(process);

  int exitCode = await process.exitCode;
  if (exitCode != 0) {
    throw Exception(
        "$executable ${arguments.join(' ')} failed with exit code $exitCode");
  }

  final output = await collector.output;
  return output.toString().split(RegExp('\r?\n'));
}

Future<Iterable<String>> _flutter(List<String> arguments, {String? cwd}) =>
    _exec('flutter', arguments, cwd: cwd);

Future<Iterable<String>> _runPlugin(Directory cwd) => _exec(
      'dart',
      [
        'run',
        'sentry_dart_plugin',
        '--sentry-define=url=$serverUri',
      ],
      cwd: cwd.path,
    );

Future<void> _waitForServerReady(
    Future<int> exitCode, _ProcessStreamCollector collector) async {
  int? observedExitCode;
  unawaited(exitCode.then((value) => observedExitCode = value));

  final deadline = DateTime.now().add(const Duration(seconds: 10));

  while (DateTime.now().isBefore(deadline)) {
    if (collector.outputSoFar.contains(_serverReadyLine)) {
      return;
    }

    if (observedExitCode != null) {
      throw StateError(
          'Test server exited early with code $observedExitCode.\n${collector.outputSoFar}');
    }

    await Future.delayed(const Duration(milliseconds: 100));
  }

  throw StateError(
      'Timed out waiting for test server readiness signal.\n${collector.outputSoFar}');
}

// e.g. Flutter 3.24.4 • channel stable • https://github.com/flutter/flutter.git
final _flutterVersionInfo =
    _flutter(['--version']).then((output) => output.first);

Future<Directory> _prepareTestApp(Directory tempDir, String platform) async {
  final appDir = Directory('${tempDir.path}/$appName-$platform');
  final pubspecFile = File('${appDir.path}/pubspec.yaml');
  Directory('${appDir.path}/build/web').createSync(recursive: true);
  File('${appDir.path}/build/web/main.dart.js')
      .writeAsStringSync('''//# sourceMappingURL=main.dart.js.map
''');
  // A raw string keeps the `\n` escapes, so the map stays valid JSON.
  File('${appDir.path}/build/web/main.dart.js.map').writeAsStringSync(r'''{
  "version": 3,
  "sources": ["../lib/src/main.dart"],
  "names": ["Celebrate", "ReactDOM", "render", "document", "getElementById"],
  "mappings": "AAAA,MAAMA,SAAS,GAAG,MAAM;AACtB,sBAAO,oFAAP;AACD,CAFD;;AAIAC,QAAQ,CAACC,MAAT,eACE,oBAAC,SAAD,OADF,EAEEC,QAAQ,CAACC,cAAT,CAAwB,MAAxB,CAFF",
  "sourcesContent": [
    "const Celebrate = () => {\n  return <p>It's working! 🎉🎉🎉</p>;\n};\n\nReactDOM.render(\n  <Celebrate />,\n  document.getElementById('root'),\n);"
  ]
}''');

  bool isWebLegacy = platform == 'web-legacy';
  if (isWebLegacy) {
    platform = 'web';
  }
  final buildArgs = [
    platform,
    if (['ipa', 'ios', 'ios-framework', 'macos-framework'].contains(platform))
      '--no-codesign',
    // Framework integration tests only inspect Release outputs. Avoid building
    // Debug/Profile because newer Flutter versions require Apple development
    // signing for those configurations on hosted CI runners.
    if (['ios-framework', 'macos-framework'].contains(platform)) '--no-debug',
    if (['ios-framework', 'macos-framework'].contains(platform)) '--no-profile',
    if (platform == 'web') '--source-maps',
    if (platform != 'web') '--split-debug-info=symbols',
    if (platform != 'web') '--obfuscate',
    if (platform != 'web')
      '--extra-gen-snapshot-options=--save-obfuscation-map=obfuscation.map.json',
  ];

  // In order to not run the build on every test execution, we store a hash.
  final hashFile = File('${appDir.path}/.hash');
  final hash = md5
      .convert(utf8.encode(await _flutterVersionInfo + buildArgs.toString()))
      .toString();

  if (await hashFile.exists()) {
    if (await hashFile.readAsString() != hash) {
      await appDir.delete(recursive: true);
    }
  } else if (await appDir.exists()) {
    await appDir.delete(recursive: true);
  }

  if (!await hashFile.exists()) {
    await _flutter(['create', appDir.path, '--project-name', appName]);

    await _flutter(['build', ...buildArgs], cwd: appDir.path);

    var pubspec = await pubspecFile.readAsString();
    // Remove the plus symbol from the version. Current python sever has trouble
    // parsing requests with this.
    pubspec = pubspec.replaceFirst('version: 1.0.0+1', 'version: 1.0.0');
    pubspec = pubspec.replaceFirst('dev_dependencies:',
        'dev_dependencies:\n  sentry_dart_plugin:\n    path: ../../');
    pubspec = '''
$pubspec
sentry:
  upload_debug_symbols: true
  upload_sources: true
  upload_source_maps: ${platform == 'web'}
  auth_token: auth-token
  project: sentry-dart-plugin
  org: sentry-sdks
  log_level: debug
  commits: false
  legacy_web_symbolication: ${isWebLegacy ? true : false}
  dart_symbol_map_path: obfuscation.map.json
''';
    await pubspecFile.writeAsString(pubspec);

    // Store the hash so that we don't need to rebuild the app.
    await hashFile.writeAsString(hash);
  }

  if (isWebLegacy) {
    platform = 'web-legacy';
  }

  return appDir;
}

// Unused port for the server
final _serverPort =
    ServerSocket.bind(InternetAddress.loopbackIPv4, 0).then((socket) {
  var port = socket.port;
  socket.close();
  return port;
});

class _ProcessStreamCollector {
  final _output = StringBuffer();
  final _futures = <Future>[];

  _ProcessStreamCollector(Process process) {
    _futures.add(process.stderr.forEach((_listen)));
    _futures.add(process.stdout.forEach((_listen)));
  }

  void _listen(List<int> data) {
    final str = utf8.decode(data);
    print(str.trim());
    _output.write(str);
  }

  String get outputSoFar => _output.toString();

  Future<String> get output =>
      Future.wait(_futures).then((_) => _output.toString());
}
