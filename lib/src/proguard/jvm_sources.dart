import 'package:file/file.dart';

import '../configuration.dart';
import '../utils/log.dart';

/// Source set folders AGP compiles Java and Kotlin from, under
/// `android/app/src/<source set>/`.
const _jvmSourceFolderNames = ['java', 'kotlin'];

/// Returns the Java/Kotlin source roots to bundle: the folders that contain
/// the package folders (`.../kotlin/io/sentry/...`).
///
/// Uses [Configuration.jvmSourcePaths] when set. Otherwise returns every
/// `android/app/src/<source set>/{java,kotlin}` of the Flutter project, so
/// the sources of every flavor and build type are included.
Future<List<String>> findJvmSourceRoots({
  required FileSystem fs,
  required Configuration config,
}) async {
  if (config.jvmSourcePaths.isNotEmpty) {
    final roots = <String>[];
    for (final path in config.jvmSourcePaths) {
      if (await fs.directory(path).exists()) {
        roots.add(path);
      } else {
        Log.current
            .warn("JVM source path not found: '$path' (jvm_source_paths).");
      }
    }
    return roots;
  }

  final srcDir = fs.directory(fs.path.join('android', 'app', 'src'));
  if (!await srcDir.exists()) {
    return [];
  }
  final roots = <String>[];
  await for (final sourceSet in srcDir.list(followLinks: false)) {
    if (sourceSet is! Directory) {
      continue;
    }
    for (final name in _jvmSourceFolderNames) {
      final root = fs.directory(fs.path.join(sourceSet.path, name));
      if (await root.exists()) {
        roots.add(root.path);
      }
    }
  }
  return roots..sort();
}

/// Copies the files of every root in [roots] into [target], keeping their
/// paths relative to their root.
///
/// `sentry-cli debug-files bundle-jvm` takes a single folder and names each
/// file by its path in it, which has to be the package path for the server
/// to find it (`io/sentry/Foo.jvm`, not `kotlin/io/sentry/Foo.jvm`). A file
/// in several source sets (e.g. one class per flavor) is taken from the
/// last root.
Future<int> stageJvmSources(
  FileSystem fs,
  List<String> roots,
  Directory target,
) async {
  var count = 0;
  for (final root in roots) {
    final rootDir = fs.directory(root);
    await for (final entity
        in rootDir.list(recursive: true, followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final relative = fs.path.relative(entity.path, from: rootDir.path);
      final destination = fs.file(fs.path.join(target.path, relative));
      await destination.parent.create(recursive: true);
      await entity.copy(destination.path);
      count++;
    }
  }
  return count;
}

/// Whether the Sentry Android Gradle Plugin already bundles the sources of
/// this build: its `sentry-debug-meta.properties` with `io.sentry.bundle-ids`
/// is in the merged assets. The SDK then reports SAGP's bundle IDs.
Future<bool> hasSagpSourceBundle(FileSystem fs, Configuration config) async {
  final assetsDir = fs.directory(
      fs.path.join(config.buildFilesFolder, 'app', 'intermediates', 'assets'));
  if (!await assetsDir.exists()) {
    return false;
  }
  await for (final entity
      in assetsDir.list(recursive: true, followLinks: false)) {
    if (entity is File &&
        fs.path.basename(entity.path) == 'sentry-debug-meta.properties' &&
        (await entity.readAsString()).contains('io.sentry.bundle-ids')) {
      return true;
    }
  }
  return false;
}
