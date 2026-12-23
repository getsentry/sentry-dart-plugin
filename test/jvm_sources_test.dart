import 'package:file/file.dart';
import 'package:file/local.dart';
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

    test('without a variant, throws when other source sets could match',
        () async {
      await expectLater(
          findJvmSourceRoots(fs: fs, config: config),
          throwsA(isA<UnknownVariantException>().having(
              (e) => e.toString(), 'message', contains('jvm_source_paths'))));
    });

    test('without a variant, takes main when only tests have other sources',
        () async {
      fs.directory('android').deleteSync(recursive: true);
      createSourceSet('main');
      createSourceSet('test');
      createSourceSet('androidTest');
      createSourceSet('testFree');
      // The Flutter template's debug source set has only a manifest.
      fs.directory('android/app/src/debug').createSync();

      expect(await findJvmSourceRoots(fs: fs, config: config), [root('main')]);
    });

    test('without a variant, uses jvm_source_paths', () async {
      fs.directory('custom').createSync();
      config.jvmSourcePaths = ['custom'];

      expect(await findJvmSourceRoots(fs: fs, config: config), ['custom']);
    });

    test('jvm_source_paths wins over the variant', () async {
      fs.directory('custom').createSync();
      config.jvmSourcePaths = ['custom'];

      expect(
          await findJvmSourceRoots(fs: fs, config: config, variant: 'release'),
          ['custom']);
    });
  });

  group('findSagpDebugMeta', () {
    void writeProperties(String path,
            [String content = 'io.sentry.bundle-ids=abc']) =>
        fs.file(path)
          ..createSync(recursive: true)
          ..writeAsStringSync(content);

    test('finds the file in the assets of the variant', () async {
      const path = 'build/app/intermediates/assets/release/mergeReleaseAssets/'
          'sentry-debug-meta.properties';
      writeProperties(path);

      final meta = await findSagpDebugMeta(fs, config, variant: 'release');
      expect(meta?.path, path);
      expect(meta?.bundlesSources, isTrue);
    });

    test('finds the file in the merged assets of older AGP', () async {
      const path = 'build/app/intermediates/merged_assets/release/out/'
          'sentry-debug-meta.properties';
      writeProperties(path);

      expect((await findSagpDebugMeta(fs, config, variant: 'release'))?.path,
          path);
    });

    test("ignores another variant's file", () async {
      writeProperties('build/app/intermediates/assets/debug/mergeDebugAssets/'
          'sentry-debug-meta.properties');

      expect(await findSagpDebugMeta(fs, config, variant: 'release'), isNull);
    });

    test('finds a file with a ProGuard UUID', () async {
      const path = 'build/app/intermediates/assets/release/mergeReleaseAssets/'
          'sentry-debug-meta.properties';
      writeProperties(path, 'io.sentry.ProguardUuids=abc');

      final meta = await findSagpDebugMeta(fs, config, variant: 'release');
      expect(meta?.path, path);
      expect(meta?.bundlesSources, isFalse);
    });

    test('ignores a file with neither bundle IDs nor a ProGuard UUID',
        () async {
      writeProperties(
          'build/app/intermediates/assets/release/mergeReleaseAssets/'
              'sentry-debug-meta.properties',
          'io.sentry.build-tool=gradle');

      expect(await findSagpDebugMeta(fs, config, variant: 'release'), isNull);
    });

    test('ignores an unreadable file', () async {
      fs.file('build/app/intermediates/assets/release/mergeReleaseAssets/'
          'sentry-debug-meta.properties')
        ..createSync(recursive: true)
        ..writeAsBytesSync([0xff, 0xfe, 0xfd]);

      expect(await findSagpDebugMeta(fs, config, variant: 'release'), isNull);
    });
  });

  group('dateMappings', () {
    const free = 'build/app/outputs/mapping/freeRelease/mapping.txt';
    const paid = 'build/app/outputs/mapping/paidRelease/mapping.txt';

    void writeMapping(String path, DateTime modified) => fs.file(path)
      ..createSync(recursive: true)
      ..setLastModifiedSync(modified);

    void writeApk(String variant, String dir, DateTime modified) {
      fs.file('$dir/output-metadata.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"variantName": "$variant", '
            '"elements": [{"outputFile": "app.apk"}]}');
      fs.file('$dir/app.apk')
        ..createSync()
        ..setLastModifiedSync(modified);
    }

    Future<List<String>> order(List<String> mappings) async =>
        (await dateMappings(fs, config, mappings)).map((m) => m.path).toList();

    setUp(() {
      writeMapping(free, DateTime(2026, 1, 1));
      writeMapping(paid, DateTime(2026, 1, 1));
    });

    test('dates a mapping without a package by its own time', () async {
      final dated = await dateMappings(fs, config, [free]);

      expect(dated.single.path, free);
      expect(dated.single.builtAt, DateTime(2026, 1, 1));
    });

    test('without packages, puts the newest mapping first', () async {
      writeMapping(paid, DateTime(2026, 1, 2));

      expect(await order([free, paid]), [paid, free]);
    });

    test('puts the variant whose APK is newest first', () async {
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 2));
      writeApk('paidRelease', 'build/app/outputs/apk/paid/release',
          DateTime(2026, 1, 3));

      final dated = await dateMappings(fs, config, [free, paid]);
      expect(dated.map((m) => m.path), [paid, free]);
      expect(dated.map((m) => m.builtAt),
          [DateTime(2026, 1, 3), DateTime(2026, 1, 2)]);
    });

    test('puts the variant whose AAB is newest first', () async {
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 2));
      fs.file('build/app/outputs/bundle/paidRelease/app-paid-release.aab')
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime(2026, 1, 3));

      expect(await order([free, paid]), [paid, free]);
    });

    test('ignores other files next to the AAB', () async {
      const bundle = 'build/app/outputs/bundle/paidRelease';
      fs.file('$bundle/app-paid-release.aab')
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime(2026, 1, 2));
      fs.file('$bundle/checksums.txt')
        ..createSync()
        ..setLastModifiedSync(DateTime(2026, 1, 3));

      final dated = await dateMappings(fs, config, [paid]);
      expect(dated.single.builtAt, DateTime(2026, 1, 2));
    });

    test('reads the variant of AGP 4.1 output metadata', () async {
      writeApk('processFreeReleaseResources',
          'build/app/outputs/apk/free/release', DateTime(2026, 1, 3));
      writeApk('processPaidReleaseResources',
          'build/app/outputs/apk/paid/release', DateTime(2026, 1, 2));

      expect(await order([paid, free]), [free, paid]);
    });

    test('dates a mapping newer than its package by the mapping', () async {
      // freeRelease was built last, but its package was moved away.
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2025, 1, 1));
      writeMapping(free, DateTime(2026, 1, 2));

      final dated = await dateMappings(fs, config, [paid, free]);
      expect(dated.first.path, free);
      expect(dated.first.builtAt, DateTime(2026, 1, 2));
    });

    test('ignores output metadata that is not JSON', () async {
      fs.file('build/app/outputs/apk/paid/release/output-metadata.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('not json');
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 2));

      expect(await order([paid, free]), [free, paid]);
    });

    test('ignores output metadata that cannot be read', () async {
      fs.file('build/app/outputs/apk/paid/release/output-metadata.json')
        ..createSync(recursive: true)
        ..writeAsBytesSync([0xff, 0xfe, 0xfd]);
      writeApk('freeRelease', 'build/app/outputs/apk/free/release',
          DateTime(2026, 1, 2));

      expect(await order([paid, free]), [free, paid]);
    });
  });

  // The memory file system can't list a folder through a link, nor dates a
  // folder by its last deletion: these run on the local one.
  group('on the local file system', () {
    late Directory temp;
    late String root;

    setUp(() {
      fs = const LocalFileSystem();
      temp = fs.systemTempDirectory.createTempSync('jvm_sources_test');
      root = fs.path.join(temp.path, 'kotlin');
      fs.file(fs.path.join(root, 'io', 'Foo.kt')).createSync(recursive: true);
    });

    tearDown(() => temp.deleteSync(recursive: true));

    String inTemp(String path) => fs.path.join(temp.path, path);

    group('findSourceChangedSince', () {
      late DateTime built;

      setUp(() {
        built = DateTime.now().add(const Duration(hours: 1));
      });

      test('is null when nothing changed after the build', () async {
        expect(await findSourceChangedSince(fs, [root], built), isNull);
      });

      test('finds a file changed after the build', () async {
        final file = fs.file(fs.path.join(root, 'io', 'Foo.kt'))
          ..setLastModifiedSync(built.add(const Duration(hours: 1)));

        expect(await findSourceChangedSince(fs, [root], built), file.path);
      });

      test('finds a folder whose file was deleted after the build', () async {
        final io = fs.directory(fs.path.join(root, 'io'));
        final bar = fs.file(fs.path.join(io.path, 'Bar.kt'))..createSync();
        built = io.statSync().modified;
        // Past the time resolution of every file system.
        await Future<void>.delayed(const Duration(milliseconds: 2100));
        bar.deleteSync();

        expect(await findSourceChangedSince(fs, [root], built), io.path);
      });

      test('follows a link to a folder', () async {
        final baz = fs.file(inTemp('shared/Baz.kt'))
          ..createSync(recursive: true)
          ..setLastModifiedSync(built.add(const Duration(hours: 1)));
        fs
            .link(fs.path.join(root, 'io', 'shared'))
            .createSync(fs.path.dirname(baz.path));

        expect(await findSourceChangedSince(fs, [root], built),
            fs.path.join(root, 'io', 'shared', 'Baz.kt'));
      });
    });

    group('stageJvmSources', () {
      late Directory target;

      setUp(() {
        target = fs.directory(inTemp('staged'))..createSync();
      });

      List<String> staged() => target
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => fs.path.relative(f.path, from: target.path))
          .toList()
        ..sort();

      test('stages files by their path in the root', () async {
        expect(await stageJvmSources(fs, [root], target), 1);
        expect(staged(), ['src/main/kotlin/io/Foo.kt']);
      });

      test('keeps the layout of a module folder', () async {
        // sentry-cli finds the package path after `src/<source set>/kotlin/`
        // and leaves out `build/` itself.
        final module = inTemp('module');
        fs
            .file(fs.path.join(module, 'src', 'main', 'kotlin', 'Bar.kt'))
            .createSync(recursive: true);
        fs
            .file(fs.path.join(module, 'build', 'Generated.kt'))
            .createSync(recursive: true);

        expect(await stageJvmSources(fs, [root, module], target), 3);
        expect(staged(), [
          'build/Generated.kt',
          'src/main/kotlin/Bar.kt',
          'src/main/kotlin/io/Foo.kt',
        ]);
      });

      test('follows links to files and folders', () async {
        fs.file(inTemp('shared/Bar.kt')).createSync(recursive: true);
        fs.file(inTemp('other/Baz.kt')).createSync(recursive: true);
        fs
            .link(fs.path.join(root, 'io', 'shared'))
            .createSync(inTemp('shared'));
        fs
            .link(fs.path.join(root, 'io', 'Baz.kt'))
            .createSync(inTemp('other/Baz.kt'));

        expect(await stageJvmSources(fs, [root], target), 3);
        expect(staged(), [
          'src/main/kotlin/io/Baz.kt',
          'src/main/kotlin/io/Foo.kt',
          'src/main/kotlin/io/shared/Bar.kt',
        ]);
      });

      test('lists a folder reached through a link loop once', () async {
        fs
            .link(fs.path.join(root, 'io', 'loop'))
            .createSync(fs.path.join(root, 'io'));

        expect(await stageJvmSources(fs, [root], target), 1);
        expect(staged(), ['src/main/kotlin/io/Foo.kt']);
      });

      test('skips a broken link', () async {
        fs
            .link(fs.path.join(root, 'io', 'Gone.kt'))
            .createSync(inTemp('missing.kt'));

        expect(await stageJvmSources(fs, [root], target), 1);
        expect(staged(), ['src/main/kotlin/io/Foo.kt']);
      });
    });
  });
}
