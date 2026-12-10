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
  /// to the map to avoid this. See [_prependDebugIdMarkerToMapFile] for more
  /// details. When this is improved in Sentry we can remove the marker and
  /// just upload the map without modifications.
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
    var canUpdateMarker = true;

    try {
      for (final String debugFilePath in debugFilePaths) {
        final lookup = await _fetchDebugId(
          processManager: processManager,
          cliPath: cliPath,
          logLevel: config.logLevel,
          debugFilePath: debugFilePath,
        );
        final debugId = lookup.id;
        if (debugId == null) {
          // The CLI needs the debug ID to pair the map with the debug file.
          Log.current.warn('Could not resolve debug ID for $debugFilePath: '
              '${lookup.reason}. Skipping its obfuscation map upload.');
          continue;
        }
        if (canUpdateMarker) {
          canUpdateMarker =
              await _updateDebugIdMarkerInMapFile(symbolMapPath, debugId);
        }
        Log.current.debug('Resolved debug id "$debugId" for "$debugFilePath".');

        Log.current.debug(
            "Uploading Dart symbol map '$symbolMapPath' paired with '$debugFilePath'");

        final args = [
          'dart-symbol-map',
          'upload',
          '--debug-id',
          debugId,
          ...config.logLevelArgs(),
          ...config.orgProjectArgs(),
          symbolMapPath,
        ];

        final outcome = await runCli(processManager, [cliPath, ...args],
            environment: config.cliEnvironment(),
            operation:
                'Upload Dart obfuscation map ${_basename(symbolMapPath)} for ${_basename(debugFilePath)}');
        counts.update(outcome, (count) => count + 1, ifAbsent: () => 1);
      }
    } finally {
      // The marker is only an upload-time checksum discriminator. Remove it so
      // the user-provided obfuscation map is not left modified after the run.
      if (canUpdateMarker) {
        await _updateDebugIdMarkerInMapFile(symbolMapPath, null);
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

  /// Returns the debug id for the given [debugFilePath] by invoking:
  ///   sentry debug-files check --json /debug_file_path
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

      final objects = decoded['objects'];
      if (objects is List && objects.isNotEmpty) {
        final first = objects.first;
        if (first is Map) {
          final id = first['debugId'];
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

  /// Reads the Dart symbol map at [mapPath] and updates the leading debug id
  /// marker. If [debugId] is non-null, the array starts with
  /// ["SENTRY_DEBUG_ID_MARKER", debugId]. If [debugId] is null, any previous
  /// marker is removed. Returns false if the input is not a JSON array, so
  /// subsequent pairings and cleanup skip marker edits on that map.
  static Future<bool> _updateDebugIdMarkerInMapFile(
    String mapPath,
    String? debugId,
  ) async {
    try {
      final File file = File(mapPath);
      if (!await file.exists()) {
        if (debugId != null) {
          Log.current.warn(
              "Cannot modify Dart symbol map: file does not exist at '$mapPath'.");
        }
        return true;
      }

      final String raw = await file.readAsString();
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! List) {
        Log.current.warn(
            'Cannot modify Dart symbol map: top-level JSON is not an array.');
        return false;
      }

      final List<dynamic> original = List<dynamic>.from(decoded);

      // If the file already has the same marker, do nothing to keep it untouched.
      if (debugId != null &&
          original.length >= 2 &&
          original[0] == _debugIdMarker &&
          original[1] == debugId) {
        return true;
      }

      final List<dynamic> tail =
          original.isNotEmpty && original.first == _debugIdMarker
              ? original.length > 2
                  ? original.sublist(2)
                  : <dynamic>[]
              : original;

      final List<dynamic> updated = debugId == null
          ? tail
          : <dynamic>[
              _debugIdMarker,
              debugId,
              ...tail,
            ];

      await file.writeAsString(jsonEncode(updated));
    } catch (e) {
      Log.current.warn('Failed to modify Dart symbol map before upload: $e');
      return e is! FormatException;
    }
    return true;
  }
}

class _DebugIdLookup {
  _DebugIdLookup({this.id, this.reason});

  final String? id;
  final String? reason;
}
