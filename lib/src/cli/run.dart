import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:process/process.dart';

import '../utils/log.dart';

final _warning =
    RegExp(r'^\s*(?:-\s*)?warn(?:ing)?(?:\s*:\s*|\s+)', caseSensitive: false);

// sentry-cli log records print `  WARN    <chrono local time> message`.
final _logTimestamp = RegExp(
    r'^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:\s*(?:[+-]\d{2}:?\d{2}|Z))?\s+');

// sentry-cli log records print `  ERROR   <chrono local time> message`.
final _errorRecord = RegExp(r'^\s*ERROR\s+');

final _uploadedDebugFiles =
    RegExp(r'^> Uploaded [1-9]\d* missing debug information files?$');

enum CliOutcome {
  completed('completed'),
  uploaded('uploaded'),
  alreadyPresent('already on the server'),
  noFiles('no files found');

  const CliOutcome(this.description);
  final String description;
}

class CliFailure extends ExitError {
  CliFailure(super.code, super.message, {this.cause});

  /// The explanation sentry-cli gave for the failure.
  final String? cause;
}

// Keep the explicit error and its indented cause chain independently of later
// progress messages. Older CLI versions can also fail with plain text.
class _CliDiagnostics {
  static final _logRecord = RegExp(r'^\s*(?:DEBUG|TRACE|INFO)\s+');
  static final _error = RegExp(r'^error:\s*', caseSensitive: false);
  final error = <String>[];
  final tail = ListQueue<String>();
  bool _inError = false;

  void add(String line) {
    final text = line.trim();
    if (text.isEmpty) return;
    if (_logRecord.hasMatch(line) ||
        text.startsWith('Add --log-level=') ||
        text.startsWith('Please attach the full debug log')) {
      _inError = false;
      return;
    }
    final clipped = text.length > 500 ? '${text.substring(0, 500)}…' : text;
    if (tail.length == 8) tail.removeFirst();
    tail.add(clipped);

    if (_error.hasMatch(text)) {
      error.clear();
      error.add(clipped.replaceFirst(_error, ''));
      _inError = true;
    } else if (_inError &&
        (text == 'Caused by:' ||
            line.startsWith(' ') ||
            line.startsWith('\t'))) {
      if (error.length < 8) error.add(clipped);
    } else {
      _inError = false;
    }
  }

  static String describe(_CliDiagnostics stderr, _CliDiagnostics stdout) {
    for (final lines in [
      stderr.error,
      stdout.error,
      stderr.tail,
      stdout.tail
    ]) {
      if (lines.isEmpty) continue;
      final genericApiError = lines.length > 2 &&
          lines.first == 'API request failed' &&
          lines.elementAt(1) == 'Caused by:';
      return (genericApiError ? lines.skip(2) : lines).join('\n  ');
    }
    return 'sentry-cli provided no error details.';
  }
}

/// Runs sentry-cli and drains both pipes before reporting the outcome.
/// For JSON-producing commands the caller can consume stdout independently.
Future<CliOutcome> runCli(
  ProcessManager manager,
  List<String> command, {
  required String operation,
  Map<String, String>? environment,
  StringSink? jsonOutput,
  void Function(String)? onStdoutLine,
  Future<String?> Function(String)? formatWarning,
}) async {
  final log = Log.current;
  var outcome = CliOutcome.completed;
  final stderrDetails = _CliDiagnostics();
  final stdoutDetails = _CliDiagnostics();
  final childErrors = <String>[];

  // The report lines below match sentry-cli 3.8.2 (lib/src/cli/_sources.dart).
  // If a newer CLI rewords them, the summary falls back to "completed".
  Future<void> drain(Stream<List<int>> stream,
      {required bool diagnostic}) async {
    await for (final line in stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())) {
      if (!diagnostic) jsonOutput?.writeln(line);
      final clean = log.sanitize(line);
      if (!diagnostic) onStdoutLine?.call(clean);
      if (!diagnostic &&
          (clean == '> No debug information files found' ||
              clean == '> Found 0 debug information files' ||
              clean == '> Nothing to upload')) {
        outcome = CliOutcome.noFiles;
      }
      if (!diagnostic &&
          (clean == '> Uploaded files to Sentry' ||
              _uploadedDebugFiles.hasMatch(clean))) {
        outcome = CliOutcome.uploaded;
      } else if (!diagnostic &&
          clean == '> Nothing to upload, all files are on the server' &&
          outcome != CliOutcome.uploaded) {
        outcome = CliOutcome.alreadyPresent;
      }
      final errorRecord = _errorRecord.firstMatch(clean);
      if (errorRecord != null) {
        final message =
            clean.substring(errorRecord.end).replaceFirst(_logTimestamp, '');
        childErrors.add(message);
        log.debug(clean);
        (diagnostic ? stderrDetails : stdoutDetails).add(message);
        continue;
      }
      final warning = _warning.firstMatch(clean);
      if (warning != null) {
        final message =
            clean.substring(warning.end).replaceFirst(_logTimestamp, '');
        final formatted =
            formatWarning == null ? message : await formatWarning(message);
        if (formatted == null) continue;
        log.warn(formatted);
      } else {
        log.debug(clean);
      }
      (diagnostic ? stderrDetails : stdoutDetails).add(clean);
    }
  }

  if (log.verbose) {
    final safeCommand = [
      for (var i = 0; i < command.length; i++)
        i > 0 && command[i - 1] == '--auth-token' ? '[REDACTED]' : command[i],
    ];
    log.debug('Running ${safeCommand.map(jsonEncode).join(' ')}');
  }
  final timer = log.interactive && !log.verbose
      ? Timer(const Duration(seconds: 1), () => log.result('$operation…'))
      : null;
  try {
    final process = await manager.start(command, environment: environment);
    late final int code;
    await Future.wait<void>([
      process.exitCode.then((value) {
        code = value;
      }),
      drain(process.stdout, diagnostic: false),
      drain(process.stderr, diagnostic: true),
    ]);
    if (code != 0) {
      final detail = _CliDiagnostics.describe(stderrDetails, stdoutDetails);
      throw CliFailure(
          code, '$operation failed (sentry-cli exit $code).\n  $detail',
          cause: detail);
    }
    // A failed run reports these records as its cause instead.
    childErrors.forEach(log.warn);
    return outcome;
  } on ProcessException catch (e) {
    throw CliFailure(1, '$operation failed: ${e.message}');
  } on IOException catch (e) {
    throw CliFailure(1, '$operation failed: $e');
  } finally {
    timer?.cancel();
  }
}
