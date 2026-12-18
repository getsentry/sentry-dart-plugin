import 'package:file/file.dart';

enum BuildOutputKind {
  /// Gradle's description of the APKs in its directory.
  apkOutputMetadata,
  gradleApk,

  /// A copy of a Gradle APK that Flutter puts in `flutter-apk`.
  flutterApk,
  appBundle,
  app,
  xcarchive,
  ipa,
}

class BuildOutput {
  BuildOutput(this.kind, this.path);

  final BuildOutputKind kind;
  final String path;
}

final _iosReleaseDirectory = RegExp(r'^(iphoneos|Release(-.+)?-iphoneos)$');

/// Finds the Android and iOS release outputs that `flutter build` writes
/// under [buildDir]: APKs, app bundles, device app bundles, archives and
/// IPAs. Simulator, desktop and web outputs are not included.
Future<List<BuildOutput>> findMobileBuildOutputs(
    FileSystem fs, String buildDir) async {
  final path = fs.path;
  final android = path.join(buildDir, 'app', 'outputs');
  final ios = path.join(buildDir, 'ios');

  final outputs = <BuildOutput>[];
  Future<List<String>> find(
      String directory, bool Function(FileSystemEntity entity) test,
      {bool recursive = false}) async {
    final paths = <String>[];
    final dir = fs.directory(directory);
    if (await dir.exists()) {
      await for (final entity
          in dir.list(recursive: recursive, followLinks: false)) {
        if (test(entity)) paths.add(entity.path);
      }
    }
    // Listing order depends on the file system; keep messages stable.
    paths.sort();
    return paths;
  }

  Future<void> add(BuildOutputKind kind, String directory,
      bool Function(FileSystemEntity entity) test) async {
    final paths = await find(directory, test);
    outputs.addAll(paths.map((p) => BuildOutput(kind, p)));
  }

  bool isFile(FileSystemEntity e, String extension) =>
      e is File && e.basename.endsWith(extension);
  bool isDirectory(FileSystemEntity e, String extension) =>
      e is Directory && e.basename.endsWith(extension);

  // apk/<buildType>/ or apk/<flavor>/<buildType>/
  final gradleFiles = await find(
      path.join(android, 'apk'),
      (e) =>
          isFile(e, '.apk') ||
          (e is File && e.basename == 'output-metadata.json'),
      recursive: true);
  for (final file in gradleFiles) {
    outputs.add(BuildOutput(
        file.endsWith('.apk')
            ? BuildOutputKind.gradleApk
            : BuildOutputKind.apkOutputMetadata,
        file));
  }
  await add(BuildOutputKind.flutterApk, path.join(android, 'flutter-apk'),
      (e) => isFile(e, '.apk'));
  // bundle/<variant>/<name>.aab
  final bundles = fs.directory(path.join(android, 'bundle'));
  if (await bundles.exists()) {
    final variants = await bundles.list().where((e) => e is Directory).toList();
    variants.sort((a, b) => a.path.compareTo(b.path));
    for (final variant in variants) {
      await add(
          BuildOutputKind.appBundle, variant.path, (e) => isFile(e, '.aab'));
    }
  }

  // iphoneos/Runner.app and Release[-<flavor>]-iphoneos/Runner.app
  final iosDirectory = fs.directory(ios);
  if (await iosDirectory.exists()) {
    final products = await iosDirectory
        .list()
        .where(
            (e) => e is Directory && _iosReleaseDirectory.hasMatch(e.basename))
        .toList();
    products.sort((a, b) => a.path.compareTo(b.path));
    for (final product in products) {
      await add(
          BuildOutputKind.app, product.path, (e) => isDirectory(e, '.app'));
    }
  }
  await add(BuildOutputKind.xcarchive, path.join(ios, 'archive'),
      (e) => isDirectory(e, '.xcarchive'));
  await add(
      BuildOutputKind.ipa, path.join(ios, 'ipa'), (e) => isFile(e, '.ipa'));
  return outputs;
}
