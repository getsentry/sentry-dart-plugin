import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file/file.dart';

import 'android_metadata.dart';
import 'app_metadata.dart';
import 'build_outputs.dart';
import 'property_list.dart';
import 'zip_entries.dart';

/// The outcome of reading the release from the Android and iOS build outputs.
class ReleaseDetection {
  ReleaseDetection._({this.app, this.sources = const [], this.problem});

  /// Set when every build output reports the same release and dist.
  final AppMetadata? app;

  /// The build outputs that [app] was read from.
  final List<String> sources;

  /// Why no release was detected although build outputs were found.
  final String? problem;

  /// Whether any Android or iOS build output was found.
  bool get found => app != null || problem != null;
}

final _ipaInfoPlist = RegExp(r'^Payload/[^/]+\.app/Info\.plist$');

/// Reads the application ID (or bundle identifier), version and build number
/// of every Android and iOS build output under [buildDir], the same way
/// sentry_flutter reads them at runtime.
///
/// A release is only returned when all outputs agree. Outputs that can't be
/// read, or that disagree, make detection fail rather than picking one.
Future<ReleaseDetection> detectReleaseFromBuildOutputs(
    FileSystem fs, String buildDir) async {
  final path = fs.path;
  final apps = <String, AppMetadata>{};
  final problems = <String>[];
  final gradleApks = <String>[];
  final discoveredApks = <String>[];
  final flutterApks = <String>[];
  String describe(Exception e, String path) => e is FileSystemException
      ? '${e.path ?? path}: ${e.osError?.message ?? e.message}'
      : '$path: ${e is FormatException ? e.message : e}';

  final List<BuildOutput> outputs;
  try {
    outputs = await findMobileBuildOutputs(fs, buildDir);
  } on Exception catch (e) {
    // Detection must not stop the upload; report and fall back instead.
    return ReleaseDetection._(problem: describe(e, buildDir));
  }
  for (final output in outputs) {
    try {
      switch (output.kind) {
        case BuildOutputKind.gradleApk:
          discoveredApks.add(output.path);
          break;
        case BuildOutputKind.apkOutputMetadata:
          final directory = path.dirname(output.path);
          final apks =
              readApkOutputMetadata(await fs.file(output.path).readAsString());
          for (final entry in apks.entries) {
            final apk = path.join(directory, entry.key);
            // Describes an APK that is gone, e.g. after a partial clean.
            if (!await fs.file(apk).exists()) continue;
            apps[apk] = entry.value;
            gradleApks.add(apk);
          }
          break;
        case BuildOutputKind.flutterApk:
          flutterApks.add(output.path);
          break;
        case BuildOutputKind.appBundle:
          const manifest = 'base/manifest/AndroidManifest.xml';
          final entries =
              await readZipEntries(fs.file(output.path), (n) => n == manifest);
          if (entries[manifest] == null) {
            throw const FormatException('no $manifest');
          }
          apps[output.path] = readBundleManifest(entries[manifest]!);
          break;
        case BuildOutputKind.app:
          apps[output.path] = _readInfoPlist(await fs
              .file(path.join(output.path, 'Info.plist'))
              .readAsBytes());
          break;
        case BuildOutputKind.xcarchive:
          final applications =
              fs.directory(path.join(output.path, 'Products', 'Applications'));
          final bundles = await applications.exists()
              ? await applications
                  .list()
                  .where((e) => e is Directory && e.basename.endsWith('.app'))
                  .map((e) => e.path)
                  .toList()
              : <String>[];
          if (bundles.isEmpty) {
            throw const FormatException('no app in Products/Applications');
          }
          bundles.sort();
          for (final bundle in bundles) {
            apps[bundle] = _readInfoPlist(
                await fs.file(path.join(bundle, 'Info.plist')).readAsBytes());
          }
          break;
        case BuildOutputKind.ipa:
          final entries = await readZipEntries(
              fs.file(output.path), (n) => _ipaInfoPlist.hasMatch(n));
          if (entries.length != 1) {
            throw FormatException(
                'expected one Payload/*.app/Info.plist, found ${entries.length}');
          }
          apps[output.path] = _readInfoPlist(entries.values.single);
          break;
      }
    } on Exception catch (e) {
      problems.add(describe(e, output.path));
    }
  }

  // An APK can survive a partial clean without its metadata. Don't pick
  // another variant's release when we can't identify every APK.
  final listedApks = gradleApks.map(path.normalize).toSet();
  for (final apk in discoveredApks) {
    if (!listedApks.contains(path.normalize(apk))) {
      problems.add('$apk: not listed in output-metadata.json');
    }
  }

  // Flutter copies Gradle's APKs under its own names, so match them by
  // content. One that isn't a copy can't be read.
  final digests = <String, Digest>{};
  Future<Digest> digest(String apk) async =>
      digests[apk] ??= await sha256.bind(fs.file(apk).openRead()).first;
  for (final apk in flutterApks) {
    try {
      final size = await fs.file(apk).length();
      var copied = false;
      for (final gradleApk in gradleApks) {
        if (await fs.file(gradleApk).length() == size &&
            await digest(gradleApk) == await digest(apk)) {
          copied = true;
          break;
        }
      }
      if (!copied) {
        problems.add('$apk: not a copy of an APK in Gradle\'s '
            'output-metadata.json');
      }
    } on Exception catch (e) {
      problems.add(describe(e, apk));
    }
  }

  if (problems.isNotEmpty) {
    return ReleaseDetection._(problem: problems.join('; '));
  }
  if (apps.isEmpty) return ReleaseDetection._();

  final byRelease = <String, List<String>>{};
  for (final entry in apps.entries) {
    // The release ends with the build number, which is also the dist.
    byRelease.putIfAbsent(entry.value.release, () => []).add(entry.key);
  }
  if (byRelease.length > 1) {
    final releases = byRelease.entries
        .map((e) => '${e.key} (${e.value.join(', ')})')
        .join(', ');
    return ReleaseDetection._(
        problem: 'the build outputs report different releases: $releases');
  }
  return ReleaseDetection._(
      app: apps.values.first, sources: apps.keys.toList());
}

AppMetadata _readInfoPlist(Uint8List bytes) {
  final values = readPropertyListStrings(bytes);
  return AppMetadata(
    packageName: values['CFBundleIdentifier'],
    appName: values['CFBundleDisplayName'] ?? values['CFBundleName'],
    version: values['CFBundleShortVersionString'],
    buildNumber: values['CFBundleVersion'],
  );
}
