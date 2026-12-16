import 'dart:convert';

import 'package:file/file.dart';

import '../configuration.dart';
import '../utils/log.dart';

const noDartSymbolMapMessage =
    "Skipping Dart symbol map uploads: no 'dart_symbol_map_path' provided.";

/// Finds the Dart obfuscation map when `dart_symbol_map_path` is not set.
///
/// Candidates come from both locations, so a stale map in one of them is
/// never picked over a fresh map in the other:
/// - `<build_path>/app/obfuscation.map.json`, the path in the Sentry docs.
/// - `.json` files directly inside `symbols_path`, where the Flutter docs put
///   the map. Only searched when `symbols_path` is set explicitly and is not
///   the project root, which is also its default.
///
/// Only files shaped like an obfuscation map count. Returns the path of the
/// only candidate, or null when there are none or several, because one map is
/// paired with every debug file in the run.
Future<String?> detectDartSymbolMap({
  required FileSystem fs,
  required Configuration config,
}) async {
  final candidates = <File>[
    fs.file(
        fs.path.join(config.buildFilesFolder, 'app', 'obfuscation.map.json')),
    if (config.symbolsPathIsExplicit)
      ...await _symbolsPathCandidates(fs, config.symbolsFolder),
  ];

  // Resolved paths, so a map reached through a symlink counts once.
  final maps = <String>{};
  for (final file in candidates) {
    if (await _isObfuscationMap(file)) {
      maps.add(await file.resolveSymbolicLinks());
    }
  }

  switch (maps.length) {
    case 0:
      Log.current.info(noDartSymbolMapMessage);
      return null;
    case 1:
      Log.current
          .info("Auto-detected Dart obfuscation map at '${maps.single}'.");
      return maps.single;
    default:
      Log.current
          .warn('Skipping Dart symbol map uploads: found ${maps.length} Dart '
              'obfuscation maps (${maps.join(', ')}). '
              "Set 'dart_symbol_map_path' to the map for this build.");
      return null;
  }
}

/// `.json` files directly inside [symbolsFolder]. Symlinked files are skipped
/// so that nothing outside the directory is picked up, and a [symbolsFolder]
/// that resolves to the project root is not searched.
Future<List<File>> _symbolsPathCandidates(
    FileSystem fs, String symbolsFolder) async {
  final directory = fs.directory(symbolsFolder);
  if (!await directory.exists()) return const [];
  final resolved = await directory.resolveSymbolicLinks();
  final root = await fs.currentDirectory.resolveSymbolicLinks();
  if (fs.path.equals(resolved, root)) return const [];
  final files = await fs
      .directory(resolved)
      .list(followLinks: false)
      .where((entity) => entity is File && entity.path.endsWith('.json'))
      .cast<File>()
      .toList();
  return files..sort((a, b) => a.path.compareTo(b.path));
}

/// A Dart obfuscation map is a flat JSON array of strings holding pairs of
/// original and obfuscated names.
Future<bool> _isObfuscationMap(File file) async {
  try {
    if (!await file.exists()) return false;
    final decoded = jsonDecode(await file.readAsString());
    return decoded is List &&
        decoded.length.isEven &&
        decoded.every((entry) => entry is String);
  } on FormatException {
    return false;
  } on FileSystemException {
    return false;
  }
}
