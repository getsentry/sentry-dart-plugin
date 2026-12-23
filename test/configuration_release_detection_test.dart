import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:sentry_dart_plugin/src/configuration.dart';
import 'package:sentry_dart_plugin/src/configuration_values.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:test/test.dart';

import 'utils/build_output_fixtures.dart';

void main() {
  late FileSystem fs;
  late BuildOutputFixtures outputs;

  setUp(() {
    fs = MemoryFileSystem.test();
    injector.registerSingleton<FileSystem>(() => fs, override: true);
    fs
        .file('pubspec.yaml')
        .writeAsStringSync('name: shop\nversion: 1.2.0+42\n');
    outputs = BuildOutputFixtures(fs);
  });

  Future<Configuration> load({
    ConfigurationValues? env,
    ConfigurationValues? args,
    ConfigurationValues? file,
  }) async {
    final configuration = Configuration()
      ..loadConfig(
        platformEnvConfig: env ?? ConfigurationValues(),
        argsConfig: args ?? ConfigurationValues(),
        fileConfig: file ?? ConfigurationValues(),
      );
    await configuration.detectRelease();
    return configuration;
  }

  group('with build outputs from --build-name=2.0.0 --build-number=56', () {
    setUp(() {
      outputs.appBundle(
          manifest: bundleManifest(versionName: '2.0.0', versionCode: 56));
    });

    test('uses the release and dist of the build outputs', () async {
      final sut = await load();
      expect(sut.effectiveRelease, 'com.example.shop@2.0.0+56');
      expect(sut.effectiveDist, '56');
    });

    for (final source in ['env', 'args', 'file']) {
      test('keeps the release from $source', () async {
        final values = ConfigurationValues(release: 'custom@1');
        final sut = await load(
          env: source == 'env' ? values : null,
          args: source == 'args' ? values : null,
          file: source == 'file' ? values : null,
        );
        expect(sut.effectiveRelease, 'custom@1');
        // The dist keeps its previous default, too.
        expect(sut.effectiveDist, '42');
      });
    }

    test('keeps a configured name', () async {
      final sut = await load(file: ConfigurationValues(name: 'shop'));
      expect(sut.effectiveRelease, 'shop@2.0.0+56');
      expect(sut.effectiveDist, '56');
    });

    test('keeps the version in a configured name', () async {
      final sut = await load(args: ConfigurationValues(name: 'demo@3.0.0'));
      expect(sut.effectiveRelease, 'demo@3.0.0+56');
      expect(sut.effectiveDist, '56');
    });

    test('keeps a configured version and its build number', () async {
      final sut = await load(args: ConfigurationValues(version: '3.0.0+9'));
      expect(sut.effectiveRelease, 'com.example.shop@3.0.0+9');
      expect(sut.effectiveDist, '9');
    });

    test('keeps a configured dist', () async {
      final sut = await load(env: ConfigurationValues(dist: '7'));
      expect(sut.effectiveRelease, 'com.example.shop@2.0.0+7');
      expect(sut.effectiveDist, '7');
    });

    test('keeps the previous release with a configured name and version',
        () async {
      final sut = await load(
          file: ConfigurationValues(name: 'shop', version: '1.2.0+42'));
      expect(sut.effectiveRelease, 'shop@1.2.0+42');
      expect(sut.effectiveDist, '42');
    });

    test('keeps the previous release when web source maps are uploaded',
        () async {
      fs.directory('build/web').createSync(recursive: true);
      final sut = await load(file: ConfigurationValues(uploadSourceMaps: true));
      expect(sut.effectiveRelease, 'shop@1.2.0+42');
      expect(sut.effectiveDist, '42');
    });

    test('ignores web source maps without a web build', () async {
      final sut = await load(file: ConfigurationValues(uploadSourceMaps: true));
      expect(sut.effectiveRelease, 'com.example.shop@2.0.0+56');
    });

    test('reads build outputs under build_path only', () async {
      BuildOutputFixtures(fs, buildDir: 'out').app(
          infoPlist: xmlInfoPlist(
              bundleId: 'com.example.shop.ios', version: '2.0.0', build: '57'));
      final sut = await load(args: ConfigurationValues(buildPath: 'out'));
      expect(sut.effectiveRelease, 'com.example.shop.ios@2.0.0+57');
      expect(sut.effectiveDist, '57');
    });
  });

  test('keeps the previous release without build outputs', () async {
    final sut = await load();
    expect(sut.effectiveRelease, 'shop@1.2.0+42');
    expect(sut.effectiveDist, '42');
  });

  test('keeps the previous release when build outputs disagree', () async {
    outputs.apk(abis: [
      'armeabi-v7a',
      'arm64-v8a'
    ], abiVersionCodes: {
      'armeabi-v7a': 1042,
      'arm64-v8a': 2042,
    });
    final sut = await load();
    expect(sut.effectiveRelease, 'shop@1.2.0+42');
    expect(sut.effectiveDist, '42');
  });

  test('keeps the previous release when a build output is unreadable',
      () async {
    outputs.appBundle();
    final sut = await load();
    expect(sut.effectiveRelease, 'shop@1.2.0+42');
    expect(sut.effectiveDist, '42');
  });

  test('matches the SDK for an output without version name', () async {
    outputs.appBundle(manifest: bundleManifest(versionName: null));
    final sut = await load();
    expect(sut.effectiveRelease, 'com.example.shop+42');
    expect(sut.effectiveDist, '42');
  });

  test('matches the SDK for an output without build number', () async {
    outputs.app(infoPlist: xmlInfoPlist(build: null));
    final sut = await load();
    expect(sut.effectiveRelease, 'com.example.shop@1.2.0');
    expect(sut.effectiveDist, isNull);
  });

  group('with a version name that contains +', () {
    setUp(() {
      outputs.apk(versionName: '1.2.0+beta', versionCode: 56);
    });

    test('matches the SDK', () async {
      final sut = await load();
      expect(sut.effectiveRelease, 'com.example.shop@1.2.0+beta+56');
      expect(sut.effectiveDist, '56');
    });

    test('keeps it with a configured name', () async {
      final sut = await load(file: ConfigurationValues(name: 'shop'));
      expect(sut.effectiveRelease, 'shop@1.2.0+beta+56');
      expect(sut.effectiveDist, '56');
    });

    test('keeps it with a configured dist', () async {
      final sut = await load(env: ConfigurationValues(dist: '7'));
      expect(sut.effectiveRelease, 'com.example.shop@1.2.0+beta+7');
      expect(sut.effectiveDist, '7');
    });
  });

  test('keeps the previous release for an invalid version code', () async {
    outputs.appBundle(manifest: bundleManifest(rawVersionCode: '{}'));
    final sut = await load();
    expect(sut.effectiveRelease, 'shop@1.2.0+42');
    expect(sut.effectiveDist, '42');
  });

  test('keeps a configured name for an output without version name', () async {
    outputs.appBundle(manifest: bundleManifest(versionName: null));
    final sut = await load(file: ConfigurationValues(name: 'shop'));
    expect(sut.effectiveRelease, 'shop+42');
  });
}
