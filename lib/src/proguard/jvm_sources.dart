import 'dart:convert';

import 'package:file/file.dart';

import '../configuration.dart';
import '../utils/log.dart';

/// Source set folders AGP compiles Java and Kotlin from, under
/// `android/app/src/<source set>/`.
const _jvmSourceFolderNames = ['java', 'kotlin'];

/// The build variant a mapping belongs to (`freeRelease`), from its
/// `<build_path>/app/outputs/mapping/<variant>/mapping.txt` path, or null for
/// a mapping anywhere else (`proguard_mapping_path`), whose folder names say
/// nothing about the variant.
String? variantOfMapping(
    FileSystem fs, Configuration config, String mappingPath) {
  final variantDir = fs.path.dirname(mappingPath);
  final agpMappingDir =
      fs.path.join(config.buildFilesFolder, 'app', 'outputs', 'mapping');
  if (!fs.path.equals(fs.path.dirname(variantDir), agpMappingDir)) {
    return null;
  }
  return fs.path.basename(variantDir);
}

/// A mapping and the time its variant was last built.
class DatedMapping {
  DatedMapping(this.path, this.builtAt);

  final String path;
  final DateTime builtAt;
}

/// Dates each of [mappings] by the last build of its variant, the variant
/// built last first.
///
/// The mtime of `mapping.txt` alone can't tell: R8 leaves it untouched when
/// minification is UP-TO-DATE, e.g. after a Dart-only change. The APK or AAB
/// is packaged again on every such build. So each variant counts with the
/// newer of its mapping and its package. A build with every Gradle task
/// UP-TO-DATE rewrites neither, so this is when the variant last changed,
/// which need not be the build that just ran.
Future<List<DatedMapping>> dateMappings(
    FileSystem fs, Configuration config, List<String> mappings) async {
  final packaged = await _packagedTimesByVariant(fs, config);
  final dated = <DatedMapping>[];
  for (final mapping in mappings) {
    var time = await fs.file(mapping).lastModified();
    final packagedTime = packaged[variantOfMapping(fs, config, mapping)];
    if (packagedTime != null && packagedTime.isAfter(time)) {
      time = packagedTime;
    }
    dated.add(DatedMapping(mapping, time));
  }
  // Mappings built at the same time keep their order.
  final order = {for (var i = 0; i < dated.length; i++) dated[i]: i};
  dated.sort((a, b) {
    final byTime = b.builtAt.compareTo(a.builtAt);
    return byTime != 0 ? byTime : order[a]!.compareTo(order[b]!);
  });
  return dated;
}

/// The time each variant was last packaged: the newest file in
/// `<build_path>/app/outputs/bundle/<variant>/`, and the newest APK listed
/// by an `output-metadata.json` under `<build_path>/app/outputs/apk/`,
/// whose `variantName` names the variant (`processReleaseResources` on
/// AGP 4.1, which [_variantOfMetadata] unwraps).
Future<Map<String, DateTime>> _packagedTimesByVariant(
    FileSystem fs, Configuration config) async {
  final outputs = fs.path.join(config.buildFilesFolder, 'app', 'outputs');
  final times = <String, DateTime>{};
  void record(String variant, DateTime time) {
    final current = times[variant];
    if (current == null || time.isAfter(current)) {
      times[variant] = time;
    }
  }

  final bundleDir = fs.directory(fs.path.join(outputs, 'bundle'));
  if (await bundleDir.exists()) {
    await for (final variantDir in bundleDir.list(followLinks: false)) {
      if (variantDir is! Directory) continue;
      await for (final file in variantDir.list(followLinks: false)) {
        if (file is File) {
          record(fs.path.basename(variantDir.path), await file.lastModified());
        }
      }
    }
  }

  final apkDir = fs.directory(fs.path.join(outputs, 'apk'));
  if (await apkDir.exists()) {
    await for (final entity
        in apkDir.list(recursive: true, followLinks: false)) {
      if (entity is! File ||
          fs.path.basename(entity.path) != 'output-metadata.json') {
        continue;
      }
      final Object? json;
      try {
        json = jsonDecode(await entity.readAsString());
      } on FormatException {
        continue;
      } on FileSystemException catch (e) {
        Log.current.debug('JVM sources: cannot read ${entity.path}: $e');
        continue;
      }
      final variant =
          _variantOfMetadata(json is Map ? json['variantName'] : null);
      final elements = json is Map ? json['elements'] : null;
      if (variant is! String || elements is! List) continue;
      final dir = fs.path.dirname(entity.path);
      for (final element in elements) {
        final name = element is Map ? element['outputFile'] : null;
        if (name is! String) continue;
        final apk = fs.file(fs.path.join(dir, name));
        if (await apk.exists()) {
          record(variant, await apk.lastModified());
        }
      }
    }
  }
  return times;
}

/// The variant an `output-metadata.json` names: AGP 4.1 wrote the name of
/// the task that made it (`processFreeReleaseResources`) in place of the
/// variant (`freeRelease`).
String? _variantOfMetadata(Object? name) {
  if (name is! String) return null;
  final match = RegExp(r'^process([A-Z].*)Resources$').firstMatch(name);
  if (match == null) return name;
  final variant = match.group(1)!;
  return variant[0].toLowerCase() + variant.substring(1);
}

/// Splits a camelCase name into lowercase words: `freeArmRelease` ->
/// `[free, arm, release]`.
List<String> _words(String name) => name
    .split(RegExp(r'(?=[A-Z])'))
    .where((w) => w.isNotEmpty)
    .map((w) => w.toLowerCase())
    .toList();

/// Whether the words of [sourceSet] are a run in [variantWords]. Flavor,
/// build type, combined flavor and variant source sets are all such runs of
/// the variant name (`free`, `release`, `freeArm`, `freeArmRelease` for
/// `freeArmRelease`).
///
/// The flavor dimensions aren't known here, so a flavor whose name starts
/// another's (`prod` and `prodEu` in one dimension) looks like a flavor of
/// it, the same as `prod` and `eu` in two dimensions: building `prodEu`
/// then also takes `prod`'s sources. Such apps set `jvm_source_paths`.
bool _isPartOfVariant(List<String> sourceSet, List<String> variantWords) {
  for (var i = 0; i + sourceSet.length <= variantWords.length; i++) {
    var match = true;
    for (var j = 0; j < sourceSet.length; j++) {
      if (variantWords[i + j] != sourceSet[j]) {
        match = false;
        break;
      }
    }
    if (match) return true;
  }
  return false;
}

/// Returns the Java/Kotlin source roots to bundle: the folders that contain
/// the package folders (`.../kotlin/io/sentry/...`).
///
/// Uses [Configuration.jvmSourcePaths] when set. Otherwise returns the
/// `android/app/src/<source set>/{java,kotlin}` folders the Android Gradle
/// Plugin compiles [variant] from: `main`, then its flavors, build type and
/// the variant itself, so another variant's copy of a class is never
/// bundled (but see [_isPartOfVariant] for flavors that start another
/// flavor's name). With no [variant], returns those of every source set but
/// the test ones.
Future<List<String>> findJvmSourceRoots({
  required FileSystem fs,
  required Configuration config,
  String? variant,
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
  final variantWords = variant == null ? null : _words(variant);
  // Source set name -> number of variant words it covers (main: 0), which
  // orders them from the most general to the most specific.
  final sourceSets = <String, int>{};
  await for (final entity in srcDir.list(followLinks: false)) {
    if (entity is! Directory) {
      continue;
    }
    final name = fs.path.basename(entity.path);
    if (name == 'main') {
      sourceSets[name] = 0;
      continue;
    }
    final words = _words(name);
    if (variantWords == null) {
      // Test sources are never in the app.
      if (words.first != 'test' && !name.startsWith('androidTest')) {
        sourceSets[name] = words.length;
      }
    } else if (_isPartOfVariant(words, variantWords)) {
      sourceSets[name] = words.length;
    }
  }
  final ordered = sourceSets.keys.toList()
    ..sort((a, b) {
      final bySpecificity = sourceSets[a]!.compareTo(sourceSets[b]!);
      return bySpecificity != 0 ? bySpecificity : a.compareTo(b);
    });

  final roots = <String>[];
  for (final sourceSet in ordered) {
    for (final name in _jvmSourceFolderNames) {
      final root = fs.directory(fs.path.join(srcDir.path, sourceSet, name));
      if (await root.exists()) {
        roots.add(root.path);
      }
    }
  }
  return roots;
}

/// The files and folders under [root], links followed, by their path under
/// [root]. A folder reached again through a link (a link loop, or two links
/// to one folder) is listed once. Broken links are left out.
Future<List<FileSystemEntity>> _listSources(FileSystem fs, String root) async {
  final listed = <String>{};
  final found = <FileSystemEntity>[];
  Future<void> walk(Directory dir) async {
    if (!listed.add(await dir.resolveSymbolicLinks())) {
      Log.current.debug('JVM sources: skipping ${dir.path}, a link to a '
          'folder already listed.');
      return;
    }
    found.add(dir);
    await for (final entity in dir.list(followLinks: true)) {
      if (entity is Directory) {
        await walk(entity);
      } else if (entity is File) {
        found.add(entity);
      } else {
        Log.current
            .info('JVM sources: skipping ${entity.path}, a broken link.');
      }
    }
  }

  await walk(fs.directory(root));
  return found;
}

/// The first file or folder under [roots] changed after [time], or null.
///
/// A folder counts because deleting or renaming a file changes only the
/// folder it was in.
Future<String?> findSourceChangedSince(
    FileSystem fs, List<String> roots, DateTime time) async {
  for (final root in roots) {
    for (final entity in await _listSources(fs, root)) {
      if ((await entity.stat()).modified.isAfter(time)) {
        return entity.path;
      }
    }
  }
  return null;
}

/// Copies the files of every root in [roots] into [target], keeping their
/// paths relative to their root, links followed.
///
/// `sentry-cli debug-files bundle-jvm` takes a single folder and names each
/// file by its path in it, which has to be the package path for the server
/// to find it (`io/sentry/Foo.jvm`, not `kotlin/io/sentry/Foo.jvm`). A file
/// in several roots is taken from the last one, the most specific source set
/// in [findJvmSourceRoots]'s order.
Future<int> stageJvmSources(
  FileSystem fs,
  List<String> roots,
  Directory target,
) async {
  var count = 0;
  for (final root in roots) {
    for (final entity in await _listSources(fs, root)) {
      if (entity is! File) {
        continue;
      }
      final relative = fs.path.relative(entity.path, from: root);
      final destination = fs.file(fs.path.join(target.path, relative));
      await destination.parent.create(recursive: true);
      await entity.copy(destination.path);
      count++;
    }
  }
  return count;
}

/// A `sentry-debug-meta.properties` of the Sentry Android Gradle Plugin
/// that rules out a source bundle of this plugin.
class SagpDebugMeta {
  SagpDebugMeta(this.path, {required this.bundlesSources});

  final String path;

  /// Whether SAGP bundles the sources itself (`io.sentry.bundle-ids`). If
  /// not, the file has a ProGuard UUID (`io.sentry.ProguardUuids`), which
  /// the SDK reports in place of an ID derived from the R8 map ID.
  final bool bundlesSources;
}

/// The `sentry-debug-meta.properties` of the Sentry Android Gradle Plugin
/// with `io.sentry.bundle-ids` or `io.sentry.ProguardUuids` in the merged
/// assets of [variant], or null. Either way, a bundle under the ID derived
/// from the R8 map ID would never be used.
///
/// Only the assets of [variant] count: a file left by another variant says
/// nothing about this build. With no [variant], every variant's do.
Future<SagpDebugMeta?> findSagpDebugMeta(
  FileSystem fs,
  Configuration config, {
  String? variant,
}) async {
  final intermediates =
      fs.path.join(config.buildFilesFolder, 'app', 'intermediates');
  // AGP 7.1+ merges into `assets/<variant>/`, older AGP into
  // `merged_assets/<variant>/`.
  for (final folder in ['assets', 'merged_assets']) {
    final dir = fs.directory(variant == null
        ? fs.path.join(intermediates, folder)
        : fs.path.join(intermediates, folder, variant));
    if (!await dir.exists()) {
      continue;
    }
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File ||
          fs.path.basename(entity.path) != 'sentry-debug-meta.properties') {
        continue;
      }
      final List<String> keys;
      try {
        keys = (await entity.readAsLines())
            .map((line) => line.split('=').first.trim())
            .toList();
      } on FileSystemException catch (e) {
        Log.current.debug('JVM sources: cannot read ${entity.path}: $e');
        continue;
      }
      if (keys.contains('io.sentry.bundle-ids')) {
        return SagpDebugMeta(entity.path, bundlesSources: true);
      }
      if (keys.contains('io.sentry.ProguardUuids')) {
        return SagpDebugMeta(entity.path, bundlesSources: false);
      }
    }
  }
  return null;
}
