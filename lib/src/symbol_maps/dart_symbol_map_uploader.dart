import 'dart:convert';
import 'dart:io';

import 'package:process/process.dart';
import 'package:sentry_dart_plugin/src/utils/sentry_cli_args.dart';

import '../configuration.dart';
import '../cli/debug_id.dart';
import '../cli/run.dart';
import '../utils/injector.dart';
import '../utils/log.dart';

/// Uploads a Dart obfuscation map paired with each provided native debug file.
///
/// For every [debugFilePaths] entry, this emits one CLI invocation equivalent to:
///
/// ```
/// sentry dart-symbol-map upload --debug-id <debug-id> [--log-level ...]
///   --org ... --project ... /path-to-map
/// ```
///
/// The URL and auth token are passed through the environment, see
/// [SentryCliArgs.cliEnvironment].
class DartSymbolMapUploader {
  /// Uploads [symbolMapPath] for each entry in [debugFilePaths].
  ///
  /// Before uploading the map, we additionally fetch the debug id for the
  /// debug file and prepend it to the map. This is necessary because Sentry
  /// will reject maps with equivalent content. We artificially add a marker
  /// to the map to avoid this. When this is improved in Sentry we can remove
  /// the marker and just upload the map without modifications.
  ///
  /// The marker is only ever written to a copy of the map in a private
  /// temporary directory, never to [symbolMapPath] itself. The copy keeps the
  /// original file name because sentry-cli names the uploaded object after it.
  ///
  /// Throws [ExitError] on the first non-zero CLI exit code.
  static Future<void> addDebugIdMarkerAndUpload({
    required Configuration config,
    required String symbolMapPath,
    required Iterable<String> debugFilePaths,
  }) async {
    final cliPath = config.cliPath;
    if (cliPath == null) {
      Log.current
          .warn('Skipping Dart symbol map uploads: no CLI path provided.');
      return;
    }

    final ProcessManager processManager = injector.get<ProcessManager>();

    final counts = <CliOutcome, int>{};
    final List<dynamic>? tail = await _readMapWithoutMarker(symbolMapPath);
    final Directory? tempDir = tail == null ? null : await _createTempDir();
    // Cleared after a failed copy write so the rest upload the original.
    var writeCopies = tempDir != null;

    try {
      for (final String debugFilePath in debugFilePaths) {
        final lookup = await fetchDebugId(
          processManager: processManager,
          cliPath: cliPath,
          logLevel: config.cliLogLevel,
          debugFilePath: debugFilePath,
        );
        final debugId = lookup.id;
        if (debugId == null) {
          // The CLI needs the debug ID to pair the map with the debug file.
          Log.current.warn('Could not resolve debug ID for $debugFilePath: '
              '${lookup.reason}. Skipping its obfuscation map upload.');
          continue;
        }
        Log.current.debug('Resolved debug id "$debugId" for "$debugFilePath".');

        var uploadPath = symbolMapPath;
        if (writeCopies && tail != null && tempDir != null) {
          try {
            uploadPath = await _writeMapCopy(
              tempDir: tempDir,
              symbolMapPath: symbolMapPath,
              contents: [_debugIdMarker, debugId, ...tail],
            );
          } catch (e) {
            Log.current.warn(
                'Failed to write a copy of the Dart symbol map before upload, '
                'uploading the original instead: $e');
            writeCopies = false;
          }
        }

        Log.current.debug(
            "Uploading Dart symbol map '$symbolMapPath' paired with '$debugFilePath'");

        final args = [
          'dart-symbol-map',
          'upload',
          '--debug-id',
          debugId,
          ...config.logLevelArgs(),
          ...config.orgProjectArgs(),
          uploadPath,
        ];

        final outcome = await runCli(processManager, [cliPath, ...args],
            environment: config.cliEnvironment(),
            operation:
                'Upload Dart obfuscation map ${_basename(symbolMapPath)} for ${_basename(debugFilePath)}');
        counts.update(outcome, (count) => count + 1, ifAbsent: () => 1);
      }
    } finally {
      if (tempDir != null) {
        try {
          await tempDir.delete(recursive: true);
        } catch (e) {
          Log.current.debug(
              "Failed to delete temporary Dart symbol map directory '${tempDir.path}': $e");
        }
      }
      // Report uploads that finished before a failure stopped the loop.
      for (final entry in counts.entries) {
        final count = entry.value;
        Log.current.result(
            'Dart obfuscation map ($count debug ${count == 1 ? 'file' : 'files'}): ${entry.key.description}.');
      }
    }
  }

  static String _basename(String path) => path
      .split(RegExp(r'[/\\]'))
      .lastWhere((part) => part.isNotEmpty, orElse: () => path);

  static const _debugIdMarker = 'SENTRY_DEBUG_ID_MARKER';

  /// Reads the Dart symbol map at [mapPath] and returns its entries without a
  /// leading debug id marker that older plugin versions could leave behind.
  /// Returns null, after a warning, if the map cannot be read or is not a JSON
  /// array; the original file is then uploaded unmodified.
  static Future<List<dynamic>?> _readMapWithoutMarker(String mapPath) async {
    try {
      final File file = File(mapPath);
      if (!await file.exists()) {
        Log.current.warn(
            "Cannot modify Dart symbol map: file does not exist at '$mapPath'.");
        return null;
      }

      final dynamic decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) {
        Log.current.warn(
            'Cannot modify Dart symbol map: top-level JSON is not an array.');
        return null;
      }

      return decoded.isNotEmpty && decoded.first == _debugIdMarker
          ? decoded.skip(2).toList()
          : decoded;
    } catch (e) {
      Log.current.warn('Failed to modify Dart symbol map before upload: $e');
      return null;
    }
  }

  /// Creates the private directory that holds the marked map copies. Returns
  /// null, after a warning, if it cannot be created; the original file is
  /// then uploaded unmodified.
  static Future<Directory?> _createTempDir() async {
    try {
      return await Directory.systemTemp.createTemp('sentry_dart_symbol_map_');
    } catch (e) {
      Log.current.warn('Failed to modify Dart symbol map before upload: $e');
      return null;
    }
  }

  /// Writes [contents] to a file named like [symbolMapPath] in [tempDir] and
  /// returns its path.
  static Future<String> _writeMapCopy({
    required Directory tempDir,
    required String symbolMapPath,
    required List<dynamic> contents,
  }) async {
    final copy = File(
        '${tempDir.path}${Platform.pathSeparator}${_basename(symbolMapPath)}');
    await copy.writeAsString(jsonEncode(contents));
    return copy.path;
  }
}
