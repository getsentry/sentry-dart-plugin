import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:sentry_dart_plugin/src/configuration.dart';
import 'package:sentry_dart_plugin/src/proguard/jvm_sources.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:test/test.dart';

void main() {
  late FileSystem fs;
  late Configuration config;

  setUp(() {
    fs = MemoryFileSystem.test();
    injector.registerSingleton<FileSystem>(() => fs, override: true);
    config = Configuration()
      ..buildFilesFolder = 'build'
      ..jvmSourcePaths = [];
  });

  void createSourceSet(String name, [String folder = 'kotlin']) =>
      fs.directory('android/app/src/$name/$folder').createSync(recursive: true);

  group('variantOfMapping', () {
    test('reads the variant folder of an AGP mapping', () {
      expect(
          variantOfMapping(
              fs, config, 'build/app/outputs/mapping/freeRelease/mapping.txt'),
          'freeRelease');
    });

    test('reads it from an absolute path too', () {
      expect(
          variantOfMapping(
              fs,
              config,
              fs.path
                  .absolute('build/app/outputs/mapping/release/mapping.txt')),
          'release');
    });

    test('is null for a mapping elsewhere', () {
      expect(variantOfMapping(fs, config, 'custom/mapping.txt'), isNull);
    });

    test('is null for a mapping folder outside the AGP outputs', () {
      expect(variantOfMapping(fs, config, 'ci/mapping/v1.2.3/mapping.txt'),
          isNull);
    });
  });

  group('findJvmSourceRoots', () {
    setUp(() {
      for (final name in [
        'main',
        'free',
        'paid',
        'arm',
        'freeArm',
        'debug',
        'release',
        'freeArmRelease',
        'paidRelease',
        'test',
        'androidTest',
        'testFree',
      ]) {
        createSourceSet(name);
      }
      createSourceSet('main', 'java');
    });

    String root(String sourceSet, [String folder = 'kotlin']) =>
        'android/app/src/$sourceSet/$folder';

    test('takes the source sets of the variant, main first', () async {
      expect(
        await findJvmSourceRoots(
            fs: fs, config: config, variant: 'freeArmRelease'),
        [
          root('main', 'java'),
          root('main'),
          root('arm'),
          root('free'),
          root('release'),
          root('freeArm'),
          root('freeArmRelease'),
        ],
      );
    });

    test('leaves out other flavors and build types', () async {
      final roots =
          await findJvmSourceRoots(fs: fs, config: config, variant: 'release');

      expect(roots, [root('main', 'java'), root('main'), root('release')]);
    });

    test('without a variant, takes every source set but the tests', () async {
      final roots = await findJvmSourceRoots(fs: fs, config: config);

      expect(roots, isNot(contains(root('test'))));
      expect(roots, isNot(contains(root('androidTest'))));
      expect(roots, isNot(contains(root('testFree'))));
      expect(roots.first, root('main', 'java'));
      expect(roots, containsAll([root('paid'), root('debug')]));
    });

    test('jvm_source_paths wins over the variant', () async {
      fs.directory('custom').createSync();
      config.jvmSourcePaths = ['custom'];

      expect(
          await findJvmSourceRoots(fs: fs, config: config, variant: 'release'),
          ['custom']);
    });
  });

  group('findSagpSourceBundle', () {
    void writeProperties(String path) => fs.file(path)
      ..createSync(recursive: true)
      ..writeAsStringSync('io.sentry.bundle-ids=abc');

    test('finds the file in the assets of the variant', () async {
      const path = 'build/app/intermediates/assets/release/mergeReleaseAssets/'
          'sentry-debug-meta.properties';
      writeProperties(path);

      expect(await findSagpSourceBundle(fs, config, variant: 'release'), path);
    });

    test('finds the file in the merged assets of older AGP', () async {
      const path = 'build/app/intermediates/merged_assets/release/out/'
          'sentry-debug-meta.properties';
      writeProperties(path);

      expect(await findSagpSourceBundle(fs, config, variant: 'release'), path);
    });

    test("ignores another variant's file", () async {
      writeProperties('build/app/intermediates/assets/debug/mergeDebugAssets/'
          'sentry-debug-meta.properties');

      expect(
          await findSagpSourceBundle(fs, config, variant: 'release'), isNull);
    });

    test('ignores a file without bundle IDs', () async {
      fs.file('build/app/intermediates/assets/release/mergeReleaseAssets/'
          'sentry-debug-meta.properties')
        ..createSync(recursive: true)
        ..writeAsStringSync('io.sentry.ProguardUuids=abc');

      expect(
          await findSagpSourceBundle(fs, config, variant: 'release'), isNull);
    });
  });

  group('pickBuiltMapping', () {
    const free = 'build/app/outputs/mapping/freeRelease/mapping.txt';
    const paid = 'build/app/outputs/mapping/paidRelease/mapping.txt';

    void writeApk(String variant, String dir, DateTime modified) {
      fs.file('$dir/output-metadata.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"variantName": "$variant", '
            '"elements": [{"outputFile": "app.apk"}]}');
      fs.file('$dir/app.apk')
        ..createSync()
        ..setLastModifiedSync(modified);
    }

    test('takes the only mapping', () async {
      expect(await pickBuiltMapping(fs, config, [free]), free);
    });

    test('without packages, takes the newest mapping', () async {
      expect(await pickBuiltMapping(fs, config, [free, paid]), free);
    });

    test('takes the variant whose APK is newest', () async {
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 1));
      writeApk('paidRelease', 'build/app/outputs/apk/paid/release',
          DateTime(2026, 1, 2));
      expect(await pickBuiltMapping(fs, config, [free, paid]), paid);
    });

    test('takes the variant whose AAB is newest', () async {
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 1));
      fs.file('build/app/outputs/bundle/paidRelease/app-paid-release.aab')
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime(2026, 1, 2));
      expect(await pickBuiltMapping(fs, config, [free, paid]), paid);
    });

    test('reads the variant of AGP 4.1 output metadata', () async {
      writeApk('processFreeReleaseResources',
          'build/app/outputs/apk/free/release', DateTime(2026, 1, 2));
      writeApk('processPaidReleaseResources',
          'build/app/outputs/apk/paid/release', DateTime(2026, 1, 1));
      expect(await pickBuiltMapping(fs, config, [paid, free]), free);
    });

    test('takes a mapping newer than every package', () async {
      // freeRelease was built last, but its package was moved away.
      writeApk('paidRelease', 'build/app/outputs/apk/paid/release',
          DateTime(2026, 1, 1));
      fs.file(free)
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime(2026, 1, 2));
      expect(await pickBuiltMapping(fs, config, [free, paid]), free);
    });

    test('takes the newest package over an UP-TO-DATE mapping', () async {
      fs.file(free)
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime(2026, 1, 1));
      fs.file(paid)
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime(2026, 1, 2));
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 3));
      expect(await pickBuiltMapping(fs, config, [paid, free]), free);
    });

    test('ignores unreadable output metadata', () async {
      fs.file('build/app/outputs/apk/paid/release/output-metadata.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('not json');
      expect(await pickBuiltMapping(fs, config, [free, paid]), free);
    });
  });
}
