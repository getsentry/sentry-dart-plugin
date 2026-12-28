import 'dart:convert';
import 'dart:io';

import 'package:process/process.dart';
import 'package:sentry_dart_plugin/src/utils/sentry_cli_args.dart';

import '../configuration.dart';
import '../cli/run.dart';
import '../utils/injector.dart';
import '../utils/log.dart';

/// Uploads a Dart obfuscation map paired with each provided native debug file.
///
/// For every [debugFilePaths] entry, this emits one CLI invocation equivalent to:
///
///   `SENTRY_URL=<custom-url>` sentry-cli dart-symbol-map upload
///   [--auth-token ...] [--log-level ...] --org ... --project ... [--wait]
///   /path-to-map /path-to-debug-file
///
/// We pass the custom Sentry URL via `SENTRY_URL` instead of `--url` for
/// compatibility with older sentry-cli versions that reject `--url` for the
/// `dart-symbol-map upload` subcommand.
///
/// Note: sentry-cli 3.2.0 fixed this upstream in getsentry/sentry-cli#3108.
/// Once this plugin no longer needs to support older bundled CLI versions,
/// this workaround can be replaced with the normal `--url` argument again.
///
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
        final lookup = await _fetchDebugId(
          processManager: processManager,
          cliPath: cliPath,
          logLevel: config.logLevel,
          debugFilePath: debugFilePath,
        );
        final debugId = lookup.id;
        if (debugId != null) {
          Log.current
              .debug('Resolved debug id "$debugId" for "$debugFilePath".');
        } else {
          Log.current.warn('Could not resolve debug ID for $debugFilePath: '
              '${lookup.reason}. Uploading the obfuscation map without it.');
        }

        var uploadPath = symbolMapPath;
        if (writeCopies && tail != null && tempDir != null) {
          try {
            // A missing ID uploads the copy without a marker.
            uploadPath = await _writeMapCopy(
              tempDir: tempDir,
              symbolMapPath: symbolMapPath,
              contents: [
                if (debugId != null) ...[_debugIdMarker, debugId],
                ...tail,
              ],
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
          ...config.baseArgs(includeUrl: false),
          'dart-symbol-map',
          'upload',
          ...config.orgProjectArgs(),
          uploadPath,
          debugFilePath,
        ];

        final outcome = await runCli(processManager, [cliPath, ...args],
            environment: _environmentForDartSymbolMapUpload(config),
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

  static Map<String, String>? _environmentForDartSymbolMapUpload(
    Configuration config,
  ) {
    final url = config.url;
    if (url == null || url.isEmpty) {
      return null;
    }
    return <String, String>{'SENTRY_URL': url};
  }

  /// Returns the debug id for the given [debugFilePath] by invoking:
  ///   sentry-cli debug-files check --json /debug_file_path
  /// Returns the debug ID, or why it could not be read.
  static Future<_DebugIdLookup> _fetchDebugId({
    required ProcessManager processManager,
    required String cliPath,
    required String debugFilePath,
    required String? logLevel,
  }) async {
    _DebugIdLookup unresolved(String reason) => _DebugIdLookup(reason: reason);
    try {
      final stdoutBuffer = StringBuffer();
      await runCli(
          processManager,
          [
            cliPath,
            if (logLevel != null) ...['--log-level', logLevel],
            'debug-files',
            'check',
            '--json',
            debugFilePath,
          ],
          operation: 'Read debug ID for $debugFilePath',
          jsonOutput: stdoutBuffer);
      final String output = stdoutBuffer.toString().trim();
      if (output.isEmpty) return unresolved('sentry-cli printed no output');

      final dynamic decoded = jsonDecode(output);
      if (decoded is! Map<String, dynamic>) {
        return unresolved('unexpected JSON from sentry-cli');
      }

      final variants = decoded['variants'];
      if (variants is List && variants.isNotEmpty) {
        final first = variants.first;
        if (first is Map) {
          final id = first['debug_id'];
          if (id is String && id.isNotEmpty) return _DebugIdLookup(id: id);
        }
      }
      return unresolved('no debug ID in sentry-cli output');
    } on CliFailure catch (e) {
      return unresolved(e.cause == null
          ? e.message
          : 'sentry-cli exit ${e.code} (${e.cause})');
    } on FormatException {
      return unresolved('invalid JSON from sentry-cli');
    } catch (e) {
      return unresolved('$e');
    }
  }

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

class _DebugIdLookup {
  _DebugIdLookup({this.id, this.reason});

  final String? id;
  final String? reason;
}
