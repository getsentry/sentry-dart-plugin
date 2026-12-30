import 'dart:convert';

import 'package:process/process.dart';

import 'run.dart';

/// Returns the debug id for the given [debugFilePath] by invoking:
///   sentry debug-files check --json /debug_file_path
/// Returns the debug ID, or why it could not be read.
Future<DebugIdLookup> fetchDebugId({
  required ProcessManager processManager,
  required String cliPath,
  required String debugFilePath,
  required String? logLevel,
}) async {
  DebugIdLookup unresolved(String reason) => DebugIdLookup(reason: reason);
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
        if (id is String && id.isNotEmpty) return DebugIdLookup(id: id);
      }
    }
    return unresolved('no debug ID in sentry-cli output');
  } on CliFailure catch (e) {
    return unresolved(
        e.cause == null ? e.message : 'sentry-cli exit ${e.code} (${e.cause})');
  } on FormatException {
    return unresolved('invalid JSON from sentry-cli');
  } catch (e) {
    return unresolved('$e');
  }
}

class DebugIdLookup {
  DebugIdLookup({this.id, this.reason});

  final String? id;
  final String? reason;
}
