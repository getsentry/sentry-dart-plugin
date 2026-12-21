import 'package:file/file.dart';

import '../configuration.dart';

/// Enumerates the search roots used to discover native debug files, matching
/// the existing behavior used by the plugin when uploading debug files.
///
/// This preserves current directories and files probed for:
/// - Android (apk, appbundle)
/// - Windows
/// - Linux
/// - macOS (app and framework, Release and Profile)
/// - iOS (Runner.app, Release and Profile iphoneos folders, archive, framework)
/// - iOS in Fastlane (ios/build)
Stream<String> enumerateDebugSearchRoots({
  required FileSystem fs,
  required Configuration config,
}) async* {
  final String buildDir = config.buildFilesFolder;
  final String projectRoot = fs.currentDirectory.path;

  // Android (apk, appbundle)
  yield '$buildDir/app/outputs';
  yield '$buildDir/app/intermediates';

  // Windows
  for (final subdir in ['', '/x64', '/arm64']) {
    yield '$buildDir/windows$subdir/runner/Release';
  }
  // TODO: Consider removing once Windows symbols are collected automatically.
  // Related to https://github.com/getsentry/sentry-dart-plugin/issues/173
  yield 'windows/flutter/ephemeral/flutter_windows.dll.pdb';

  // Linux
  for (final subdir in ['/x64', '/arm64']) {
    yield '$buildDir/linux$subdir/release/bundle';
  }

  // Apple. Flutter names the Xcode configurations <Mode>[-<flavor>]. Debug is
  // left out because it has no AOT symbols.

  final RegExp appleBuildDirPattern = RegExp(r'^(?:Release|Profile)(?:-.+)?$');
  final RegExp iosBuildDirPattern =
      RegExp(r'^(?:Release|Profile)(?:-.+)?-iphoneos$');

  // macOS
  yield* _enumerateBuildDirectories(
    fs: fs,
    basePath: '$buildDir/macos/Build/Products',
    buildDirPattern: appleBuildDirPattern,
  );

  // macOS (macOS-framework)
  yield* _enumerateBuildDirectories(
    fs: fs,
    basePath: '$buildDir/macos/framework',
    buildDirPattern: appleBuildDirPattern,
  );

  // iOS
  yield '$buildDir/ios/iphoneos/Runner.app';
  yield* _enumerateBuildDirectories(
    fs: fs,
    basePath: '$buildDir/ios',
    buildDirPattern: iosBuildDirPattern,
  );

  // iOS (ipa)
  yield '$buildDir/ios/archive';

  // iOS (ios-framework)
  yield* _enumerateBuildDirectories(
    fs: fs,
    basePath: '$buildDir/ios/framework',
    buildDirPattern: appleBuildDirPattern,
  );

  // iOS in Fastlane
  if (projectRoot == '/') {
    yield 'ios/build';
  } else {
    yield '$projectRoot/ios/build';
  }
}

Stream<String> _enumerateBuildDirectories({
  required FileSystem fs,
  required String basePath,
  required RegExp buildDirPattern,
}) async* {
  final baseDir = fs.directory(basePath);
  if (!await baseDir.exists()) {
    return;
  }

  final matchingPaths = <String>[];

  await for (final entity in baseDir.list()) {
    if (entity is! Directory) {
      continue;
    }

    final basename = fs.path.basename(entity.path);
    if (buildDirPattern.hasMatch(basename)) {
      matchingPaths.add(entity.path);
    }
  }

  yield* Stream<String>.fromIterable(matchingPaths);
}

/// Returns the paths to pass to `sentry-cli debug-files upload` for [root],
/// or none if [root] doesn't exist.
///
/// sentry-cli searches a directory recursively and can't exclude anything,
/// so a directory holding `.xcframework`s (from `flutter build ios-framework`)
/// is replaced by its entries, with each `.xcframework` narrowed to its device
/// slices. Simulator slices are left out: Sentry doesn't need them for
/// release builds and they are most of the upload.
Future<List<String>> debugFilesUploadPaths(FileSystem fs, String root) async {
  if (await fs.file(root).exists()) return [root];
  final directory = fs.directory(root);
  if (!await directory.exists()) return [];

  final entries = await directory.list().toList();
  bool isXcframework(FileSystemEntity e) =>
      e is Directory && e.basename.endsWith('.xcframework');
  if (!entries.any(isXcframework)) return [root];

  entries.sort((a, b) => a.path.compareTo(b.path));
  final paths = <String>[];
  for (final entry in entries) {
    if (!isXcframework(entry)) {
      paths.add(entry.path);
      continue;
    }
    final slices = await (entry as Directory)
        .list()
        .where((e) =>
            e is Directory &&
            e.basename != '_CodeSignature' &&
            !e.basename.endsWith('-simulator'))
        .map((e) => e.path)
        .toList();
    paths.addAll(slices..sort());
  }
  return paths;
}
