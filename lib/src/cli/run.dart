import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:process/process.dart';

import '../utils/log.dart';

final _warning =
    RegExp(r'^\s*(?:-\s*)?warn(?:ing)?(?:\s*:\s*|\s+)', caseSensitive: false);

enum CliOutcome {
  completed('completed'),
  uploaded('uploaded'),
  alreadyPresent('already on the server'),
  noFiles('no files found');

  const CliOutcome(this.description);
  final String description;
}

/// Runs sentry-cli and drains both pipes before reporting the outcome.
/// For JSON-producing commands the caller can consume stdout independently.
Future<CliOutcome> runCli(
  ProcessManager manager,
  List<String> command, {
  required String operation,
  Map<String, String>? environment,
  StringSink? jsonOutput,
  Future<bool> Function(String)? ignoreWarning,
}) async {
  final log = Log.current;
  var outcome = CliOutcome.completed;
  final stderrTail = ListQueue<String>();
  final stdoutTail = ListQueue<String>();
  void remember(ListQueue<String> tail, String line) {
    if (line.trim().isEmpty) return;
    if (tail.length == 8) tail.removeFirst();
    tail.add(line.length > 500 ? '${line.substring(0, 500)}…' : line);
  }

  Future<void> drain(Stream<List<int>> stream,
      {required bool diagnostic}) async {
    await for (final line in stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())) {
      if (!diagnostic) jsonOutput?.writeln(line);
      final clean = log.sanitize(line);
      if (!diagnostic &&
          (clean == '> No debug information files found' ||
              clean == '> Found 0 debug information files' ||
              clean == '> Nothing to upload')) {
        outcome = CliOutcome.noFiles;
      }
      if (!diagnostic && clean == '> Uploaded files to Sentry') {
        outcome = CliOutcome.uploaded;
      } else if (!diagnostic &&
          clean == '> Nothing to upload, all files are on the server' &&
          outcome != CliOutcome.uploaded) {
        outcome = CliOutcome.alreadyPresent;
      }
      final warning = _warning.firstMatch(clean);
      if (warning != null) {
        final message = clean.substring(warning.end);
        if (ignoreWarning != null && await ignoreWarning(message)) {
          continue;
        }
        log.warn(message);
      } else {
        log.debug(clean);
      }
      if (clean.startsWith('Add --log-level=') ||
          clean.startsWith('Please attach the full debug log')) {
        continue;
      }
      remember(diagnostic ? stderrTail : stdoutTail, clean);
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
      final tail = (stderrTail.isEmpty ? stdoutTail : stderrTail).toList();
      // sentry-cli uses a generic API error header followed by the server's cause.
      final causeIndex = tail.indexOf('Caused by:');
      final lines =
          causeIndex > 0 && tail[causeIndex - 1] == 'error: API request failed'
              ? tail.skip(causeIndex + 1)
              : tail;
      final detail = lines
          .map((line) => line
              .trim()
              .replaceFirst(RegExp(r'^error: ', caseSensitive: false), ''))
          .join('\n  ');
      final cause = detail.isEmpty ? '' : '\n  $detail';
      throw ExitError(code, '$operation failed (sentry-cli exit $code).$cause');
    }
    return outcome;
  } on ProcessException catch (e) {
    throw ExitError(1, '$operation failed: ${e.message}');
  } on IOException catch (e) {
    throw ExitError(1, '$operation failed: $e');
  } finally {
    timer?.cancel();
  }
}
