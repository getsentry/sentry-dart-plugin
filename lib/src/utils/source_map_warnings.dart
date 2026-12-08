import 'dart:convert';

import 'package:file/file.dart';

import 'log.dart';

/// sentry-cli's upload report uses the URL prefix followed by the path relative
/// to each upload root. Keep the warning when that mapping is ambiguous or a
/// file cannot be checked.
class SourceMapWarnings {
  SourceMapWarnings(this.fs, this.roots, String prefix)
      : prefix = prefix.endsWith('/') ? prefix : '$prefix/';

  final FileSystem fs;
  final List<String> roots;
  final String prefix;

  static final _missingReference = RegExp(
      r'^could not determine a source map reference \(Could not auto-detect referenced sourcemap for (.+)\)$');

  final _reportedPaths = <String>{};
  bool reportedMissingReference = false;

  Future<String?> duringInjection(String message) async {
    final path = _missingReference.firstMatch(message)?.group(1);
    if (path == null) return message;
    _reportedPaths.add(fs.path.normalize(fs.path.absolute(path)));
    return _missingReferenceWarning(path);
  }

  Future<String?> duringUpload(String message) async {
    final url = _missingReference.firstMatch(message)?.group(1);
    if (url == null) return message;
    if (await _alreadyReportedOrEmpty(url)) return null;
    return _missingReferenceWarning(url);
  }

  String _missingReferenceWarning(String path) {
    reportedMissingReference = true;
    return 'No source map reference found for $path.';
  }

  Future<bool> _alreadyReportedOrEmpty(String url) async {
    if (!url.startsWith(prefix)) return false;
    final parts = url.substring(prefix.length).split('/');
    if (parts.any((part) =>
        part.isEmpty ||
        part == '.' ||
        part == '..' ||
        fs.path.isAbsolute(part) ||
        part.contains(r'\'))) {
      return false;
    }

    var found = false;
    try {
      for (final root in roots) {
        final file = fs.file(fs.path.joinAll([root, ...parts]));
        if (!await file.exists()) continue;
        found = true;
        if (_reportedPaths.contains(fs.path.normalize(file.absolute.path))) {
          continue;
        }
        if (await file
            .openRead()
            .transform(utf8.decoder)
            .any((chunk) => chunk.trim().isNotEmpty)) {
          return false;
        }
        Log.current.debug(
            'Empty source file: ${file.path} (no source map reference needed).');
      }
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
    return found;
  }
}
