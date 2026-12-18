import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:sentry_dart_plugin/src/release_detection/android_metadata.dart';
import 'package:sentry_dart_plugin/src/release_detection/app_metadata.dart';
import 'package:sentry_dart_plugin/src/release_detection/property_list.dart';
import 'package:sentry_dart_plugin/src/release_detection/release_detector.dart';
import 'package:sentry_dart_plugin/src/release_detection/zip_entries.dart';
import 'package:test/test.dart';

import 'utils/build_output_fixtures.dart';

// Written by Python's plistlib (binary format) and zipfile (deflate), so the
// readers are checked against encoders other than the test helpers.
final _binaryInfoPlist =
    io.File('test/fixtures/release_detection/Info.plist').readAsBytesSync();
final _pythonIpa =
    io.File('test/fixtures/release_detection/Runner.ipa').readAsBytesSync();

void main() {
  group('AppMetadata', () {
    test('formats the release like LoadReleaseIntegration', () {
      final app = AppMetadata(
          packageName: 'com.example.shop', version: '1.2.0', buildNumber: '42');
      expect(app.release, 'com.example.shop@1.2.0+42');
      expect(app.dist, '42');
    });

    test('replaces characters a release cannot contain', () {
      final app = AppMetadata(
          packageName: 'com/example\\shop\t\u0000',
          version: '1.2\r\n0\r',
          buildNumber: '4\n2');
      expect(app.release, 'com_example_shop_@1.2_0_+4_2');
    });

    test('leaves out a missing version or build number', () {
      expect(
          AppMetadata(
                  packageName: 'com.example.shop',
                  version: null,
                  buildNumber: '42')
              .release,
          'com.example.shop+42');
      final noBuild = AppMetadata(
          packageName: 'com.example.shop', version: '1.2.0', buildNumber: '');
      expect(noBuild.release, 'com.example.shop@1.2.0');
      expect(noBuild.dist, isNull);
    });

    test('falls back to the app name without a package name', () {
      expect(
          AppMetadata(
                  packageName: '',
                  appName: 'Shop',
                  version: '1.2.0',
                  buildNumber: '42')
              .release,
          'Shop@1.2.0+42');
      expect(
          () => AppMetadata(
              packageName: null, version: '1.2.0', buildNumber: '42'),
          throwsFormatException);
    });
  });

  group('readPropertyListStrings', () {
    test('reads a binary property list', () {
      final values = readPropertyListStrings(_binaryInfoPlist);
      expect(values['CFBundleIdentifier'], 'com.example.shop');
      expect(values['CFBundleShortVersionString'], '1.2.0');
      expect(values['CFBundleVersion'], '42');
      // UTF-16 string object
      expect(values['CFBundleDisplayName'], 'Shöp');
      // Only top-level strings
      expect(values.containsKey('CFBundleURLName'), isFalse);
      expect(values.containsKey('LSRequiresIPhoneOS'), isFalse);
    });

    test('reads top-level strings of an XML property list', () {
      final values = readPropertyListStrings(Uint8List.fromList('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleIdentifier</key>
      <string>nested</string>
    </dict>
  </array>
  <!-- comment -->
  <key>LSRequiresIPhoneOS</key>
  <true/>
  <key>CFBundleIdentifier</key>
  <string>com.example.shop&amp;co</string>
  <key>CFBundleVersion</key>
  <string>42</string>
  <key>Empty</key>
  <string/>
</dict>
</plist>
'''
          .codeUnits));
      expect(values, {
        'CFBundleIdentifier': 'com.example.shop&co',
        'CFBundleVersion': '42',
        'Empty': '',
      });
    });

    test('rejects malformed property lists', () {
      expect(
          () => readPropertyListStrings(Uint8List.sublistView(
              _binaryInfoPlist, 0, _binaryInfoPlist.length - 40)),
          throwsFormatException);
      expect(() => readPropertyListStrings(Uint8List.fromList('{}'.codeUnits)),
          throwsFormatException);
      expect(
          () => readPropertyListStrings(Uint8List.fromList(
              '<plist version="1.0"><array></array></plist>'.codeUnits)),
          throwsFormatException);
    });
  });

  group('readZipEntries', () {
    late FileSystem fs;
    setUp(() => fs = MemoryFileSystem.test());

    test('reads only the selected entries', () async {
      final file = fs.file('Runner.ipa')..writeAsBytesSync(_pythonIpa);
      final entries = await readZipEntries(
          file, (name) => name == 'Payload/Runner.app/Info.plist');
      expect(entries.keys, ['Payload/Runner.app/Info.plist']);
      expect(entries.values.single, _binaryInfoPlist);
    });

    test('reads stored entries', () async {
      final file = fs.file('a.zip')
        ..writeAsBytesSync(zipArchive({
          'a': [1, 2],
          'b': [3]
        }, deflate: false));
      expect(await readZipEntries(file, (_) => true), {
        'a': [1, 2],
        'b': [3]
      });
    });

    test('rejects files that are not ZIP archives', () async {
      final file = fs.file('a.zip')..writeAsStringSync('not a zip');
      expect(readZipEntries(file, (_) => true), throwsFormatException);
      final truncated = fs.file('b.zip')
        ..writeAsBytesSync(zipArchive({'a': List.filled(100, 1)}).sublist(10));
      expect(readZipEntries(truncated, (_) => true), throwsFormatException);
    });
  });

  group('readApkOutputMetadata', () {
    test('reads each APK', () {
      final apks = readApkOutputMetadata('''
{"version": 3, "applicationId": "com.example.shop", "elements": [
  {"versionCode": 1042, "versionName": "1.2.0", "outputFile": "app-armeabi-v7a-release.apk"},
  {"versionCode": 2042, "versionName": "1.2.0", "outputFile": "app-arm64-v8a-release.apk"}
]}''');
      expect(apks.map((file, app) => MapEntry(file, app.release)), {
        'app-armeabi-v7a-release.apk': 'com.example.shop@1.2.0+1042',
        'app-arm64-v8a-release.apk': 'com.example.shop@1.2.0+2042',
      });
    });

    test('rejects malformed metadata', () {
      for (final json in [
        '{',
        '[]',
        '{"elements": []}',
        '{"applicationId": "a", "elements": [{"versionCode": 1}]}',
        '{"applicationId": "a", "elements": [{"versionCode": {}, "outputFile": "a.apk"}]}',
        '{"applicationId": "a", "elements": [{"versionCode": "56", "outputFile": "a.apk"}]}',
        '{"applicationId": "a", "elements": [{"versionCode": 5.5, "outputFile": "a.apk"}]}',
        '{"applicationId": "a", "elements": [{"versionName": 1, "outputFile": "a.apk"}]}',
      ]) {
        expect(() => readApkOutputMetadata(json), throwsFormatException,
            reason: json);
      }
    });
  });

  group('readBundleManifest', () {
    test('reads the application ID and version', () {
      final app = readBundleManifest(bundleManifest());
      expect(app.release, 'com.example.shop@1.2.0+42');
    });

    test('reads a version code that is only compiled', () {
      final app = readBundleManifest(
          bundleManifest(versionCode: 2100000000, compiledVersionCode: true));
      expect(app.buildNumber, '2100000000');
    });

    test('reads a manifest without a version name', () {
      final app = readBundleManifest(bundleManifest(versionName: null));
      expect(app.release, 'com.example.shop+42');
    });

    test('rejects a version code that is not an integer', () {
      expect(() => readBundleManifest(bundleManifest(rawVersionCode: 'abc')),
          throwsFormatException);
    });

    test('rejects a version name that refers to a resource', () {
      expect(() => readBundleManifest(bundleManifest(versionName: '@string/v')),
          throwsFormatException);
    });

    test('rejects malformed manifests', () {
      expect(() => readBundleManifest(bundleManifest(package: null)),
          throwsFormatException);
      expect(() => readBundleManifest(bundleManifest(rootElement: 'other')),
          throwsFormatException);
      final manifest = bundleManifest();
      expect(
          () => readBundleManifest(
              Uint8List.sublistView(manifest, 0, manifest.length - 20)),
          throwsFormatException);
      expect(
          () => readBundleManifest(Uint8List.fromList('<manifest/>'.codeUnits)),
          throwsFormatException);
    });
  });

  group('detectReleaseFromBuildOutputs', () {
    late FileSystem fs;
    late BuildOutputFixtures outputs;

    setUp(() {
      fs = MemoryFileSystem.test();
      outputs = BuildOutputFixtures(fs);
    });

    Future<ReleaseDetection> detect([String buildDir = 'build']) =>
        detectReleaseFromBuildOutputs(fs, buildDir);

    Future<void> expectDetected(String release, {List<String>? sources}) async {
      final detection = await detect();
      expect(detection.problem, isNull);
      expect(detection.app?.release, release);
      if (sources != null) expect(detection.sources, sources);
    }

    Future<String> expectProblem() async {
      final detection = await detect();
      expect(detection.found, isTrue);
      expect(detection.app, isNull);
      return detection.problem!;
    }

    test('finds nothing without Android or iOS outputs', () async {
      fs.file('build/web/main.dart.js').createSync(recursive: true);
      fs
          .file('build/app/outputs/mapping/release/mapping.txt')
          .createSync(recursive: true);
      fs
          .directory('build/macos/Build/Products/Release/shop.app')
          .createSync(recursive: true);
      fs
          .directory('build/ios/Release-iphonesimulator/Runner.app')
          .createSync(recursive: true);
      fs
          .directory('build/ios/framework/Release/App.xcframework')
          .createSync(recursive: true);
      final detection = await detect();
      expect(detection.found, isFalse);
    });

    test('reads APKs from Gradle output metadata', () async {
      outputs.apk();
      await expectDetected('com.example.shop@1.2.0+42',
          sources: ['build/app/outputs/apk/release/app-release.apk']);
    });

    test('reads flavored APKs', () async {
      outputs.apk(flavor: 'staging', applicationId: 'com.example.shop.staging');
      await expectDetected('com.example.shop.staging@1.2.0+42', sources: [
        'build/app/outputs/apk/staging/release/app-staging-release.apk'
      ]);
    });

    test('fails for split APKs with per-ABI version codes', () async {
      // Flutter's default for --split-per-abi: abiCode * 1000 + versionCode.
      outputs.apk(abis: [
        'armeabi-v7a',
        'arm64-v8a',
        'x86_64'
      ], abiVersionCodes: {
        'armeabi-v7a': 1042,
        'arm64-v8a': 2042,
        'x86_64': 4042
      });
      final problem = await expectProblem();
      expect(problem, contains('report different releases'));
      expect(problem, contains('com.example.shop@1.2.0+1042'));
      expect(problem, contains('com.example.shop@1.2.0+2042'));
      expect(problem, contains('com.example.shop@1.2.0+4042'));
    });

    test('reads split APKs that share a version code', () async {
      // -Pforce-version-code-ignoring-abi=true
      outputs.apk(abis: ['armeabi-v7a', 'arm64-v8a']);
      await expectDetected('com.example.shop@1.2.0+42');
    });

    test('fails for a Gradle APK omitted from existing metadata', () async {
      outputs.apk();
      const apk = 'build/app/outputs/apk/release/other.apk';
      fs.file(apk).createSync();
      expect(await expectProblem(), '$apk: not listed in output-metadata.json');
    });

    test('fails for a Flutter APK without Gradle output metadata', () async {
      outputs.apk();
      fs
          .file('build/app/outputs/flutter-apk/app-profile.apk')
          .createSync(recursive: true);
      expect(
          await expectProblem(),
          'build/app/outputs/flutter-apk/app-profile.apk: '
          "not a copy of an APK in Gradle's output-metadata.json");
    });

    test(
        'fails for a Flutter APK that differs from the Gradle APK of the same '
        'name', () async {
      outputs.apk();
      // Left from another build, e.g. with another application ID.
      fs
          .file('build/app/outputs/flutter-apk/app-release.apk')
          .writeAsStringSync('com.example.other app-release 7');
      expect(
          await expectProblem(),
          'build/app/outputs/flutter-apk/app-release.apk: '
          "not a copy of an APK in Gradle's output-metadata.json");
    });

    test('matches Flutter APKs to Gradle APKs by content, not name', () async {
      // Gradle: app-staging-arm64-v8a-release.apk,
      // Flutter: app-arm64-v8a-staging-release.apk
      final copies =
          outputs.apk(flavor: 'staging', abis: ['armeabi-v7a', 'arm64-v8a']);
      expect(copies, contains(endsWith('app-arm64-v8a-staging-release.apk')));
      await expectDetected('com.example.shop@1.2.0+42', sources: [
        'build/app/outputs/apk/staging/release/app-staging-armeabi-v7a-release.apk',
        'build/app/outputs/apk/staging/release/app-staging-arm64-v8a-release.apk',
      ]);
    });

    test('fails for an invalid version code in output metadata', () async {
      outputs.apk();
      final metadata =
          fs.file('build/app/outputs/apk/release/output-metadata.json');
      final json = jsonDecode(metadata.readAsStringSync()) as Map;
      (json['elements'] as List).single['versionCode'] = {};
      metadata.writeAsStringSync(jsonEncode(json));
      expect(
          await expectProblem(),
          contains(
              'output-metadata.json: invalid versionCode of app-release.apk'));
    });

    test('fails instead of throwing when build outputs cannot be listed',
        () async {
      fs = MemoryFileSystem.test(opHandle: (context, operation) {
        if (context.endsWith('app/outputs/apk') &&
            operation == FileSystemOp.exists) {
          throw const io.FileSystemException('Directory listing failed',
              'build/app/outputs/apk', io.OSError('Permission denied', 13));
        }
      });
      final detection = await detect();
      expect(detection.app, isNull);
      expect(detection.problem, 'build/app/outputs/apk: Permission denied');
    });

    test('ignores output metadata of APKs that no longer exist', () async {
      outputs.apk();
      fs.file('build/app/outputs/apk/release/app-release.apk').deleteSync();
      fs.file('build/app/outputs/flutter-apk/app-release.apk').deleteSync();
      expect((await detect()).found, isFalse);
    });

    test('fails for malformed output metadata', () async {
      outputs.apk();
      fs
          .file('build/app/outputs/apk/release/output-metadata.json')
          .writeAsStringSync('{"applicationId": 1}');
      expect(await expectProblem(), contains('output-metadata.json: missing'));
    });

    test('reads app bundles', () async {
      outputs.appBundle(manifest: bundleManifest());
      await expectDetected('com.example.shop@1.2.0+42',
          sources: ['build/app/outputs/bundle/release/app-release.aab']);
    });

    test('reads flavored app bundles', () async {
      outputs.appBundle(
          variant: 'stagingRelease',
          manifest: bundleManifest(package: 'com.example.shop.staging'));
      await expectDetected('com.example.shop.staging@1.2.0+42');
    });

    test('fails for an app bundle without a manifest', () async {
      outputs.appBundle();
      expect(await expectProblem(),
          contains('app-release.aab: no base/manifest/AndroidManifest.xml'));
    });

    test('fails for an app bundle that is not a ZIP archive', () async {
      fs.file('build/app/outputs/bundle/release/app-release.aab')
        ..createSync(recursive: true)
        ..writeAsStringSync('garbage');
      expect(await expectProblem(), contains('not a ZIP archive'));
    });

    test('reads the main app and ignores frameworks and extensions', () async {
      outputs.app(infoPlist: _binaryInfoPlist);
      outputs.app(directory: 'Release-iphoneos');
      await expectDetected('com.example.shop@1.2.0+42', sources: [
        'build/ios/Release-iphoneos/Runner.app',
        'build/ios/iphoneos/Runner.app',
      ]);
    });

    test('reads flavored apps', () async {
      outputs.app(
          directory: 'Release-staging-iphoneos',
          infoPlist: xmlInfoPlist(bundleId: 'com.example.shop.staging'));
      await expectDetected('com.example.shop.staging@1.2.0+42');
    });

    test('ignores debug, profile and simulator apps', () async {
      outputs.app();
      outputs.app(
          directory: 'Debug-iphoneos', infoPlist: xmlInfoPlist(build: '1'));
      outputs.app(
          directory: 'Profile-iphoneos', infoPlist: xmlInfoPlist(build: '1'));
      outputs.app(
          directory: 'Release-iphonesimulator',
          infoPlist: xmlInfoPlist(build: '1'));
      await expectDetected('com.example.shop@1.2.0+42');
    });

    test('fails for an app without Info.plist', () async {
      fs.directory('build/ios/iphoneos/Runner.app').createSync(recursive: true);
      expect(await expectProblem(),
          'build/ios/iphoneos/Runner.app/Info.plist: No such file or directory');
    });

    test('falls back to the app name without a bundle identifier', () async {
      outputs.app(infoPlist: xmlInfoPlist(bundleId: null));
      // CFBundleName from the fixture
      await expectDetected('shop@1.2.0+42');
    });

    test('reads archives', () async {
      outputs.xcarchive();
      await expectDetected('com.example.shop@1.2.0+42', sources: [
        'build/ios/archive/Runner.xcarchive/Products/Applications/Runner.app'
      ]);
    });

    test('fails for an archive without an app', () async {
      outputs.xcarchive(withApp: false);
      expect(await expectProblem(),
          contains('Runner.xcarchive: no app in Products/Applications'));
    });

    test('reads IPAs', () async {
      fs.file('build/ios/ipa/Runner.ipa')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_pythonIpa);
      await expectDetected('com.example.shop@1.2.0+42',
          sources: ['build/ios/ipa/Runner.ipa']);
    });

    test('fails for an IPA with several apps', () async {
      outputs.ipa(infoPlists: [xmlInfoPlist(), xmlInfoPlist()]);
      expect(await expectProblem(),
          contains('expected one Payload/*.app/Info.plist, found 2'));
    });

    test('uses outputs of every format that agree', () async {
      outputs.apk();
      outputs.appBundle(manifest: bundleManifest());
      outputs.app();
      outputs.xcarchive(infoPlist: _binaryInfoPlist);
      outputs.ipa();
      final detection = await detect();
      expect(detection.app?.release, 'com.example.shop@1.2.0+42');
      expect(detection.sources, hasLength(5));
    });

    test('fails when outputs disagree, regardless of their age', () async {
      outputs.appBundle(manifest: bundleManifest(versionCode: 41));
      outputs.app(infoPlist: xmlInfoPlist(bundleId: 'com.example.shop.ios'));
      // A stale output stays a conflict even when it is older.
      fs
          .file('build/app/outputs/bundle/release/app-release.aab')
          .setLastModifiedSync(DateTime(2000));
      expect(
          await expectProblem(),
          'the build outputs report different releases: '
          'com.example.shop@1.2.0+41 (build/app/outputs/bundle/release/app-release.aab), '
          'com.example.shop.ios@1.2.0+42 (build/ios/iphoneos/Runner.app)');
    });

    test('fails when one output of several is unreadable', () async {
      outputs.apk();
      outputs.app(infoPlist: Uint8List.fromList('garbage'.codeUnits));
      expect(
          await expectProblem(), startsWith('build/ios/iphoneos/Runner.app: '));
    });

    test('only looks in the given build directory', () async {
      outputs.apk(versionCode: 1);
      BuildOutputFixtures(fs, buildDir: 'custom/out').apk(versionCode: 7);
      final detection = await detect('custom/out');
      expect(detection.app?.release, 'com.example.shop@1.2.0+7');
      expect(detection.sources,
          ['custom/out/app/outputs/apk/release/app-release.apk']);
    });
  });
}
