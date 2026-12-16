import 'dart:math';

/// The minimum Jaro similarity for a suggestion, the same cutoff clap uses
/// for sentry-cli's own "a similar argument exists" tips.
const _threshold = 0.7;

/// Returns the candidate closest to [input], or null when none is similar.
///
/// Case, camelCase, `-` and `.` are normalized first, so `uploadSourceMaps`
/// and `upload-source-maps` both match `upload_source_maps` exactly. Ties go
/// to the earlier candidate.
String? suggest(String input, Iterable<String> candidates) {
  final target = _normalize(input);
  String? best;
  var bestScore = _threshold;
  for (final candidate in candidates) {
    final normalized = _normalize(candidate);
    if (normalized == target) return candidate;
    final score = jaro(target, normalized);
    if (score > bestScore) {
      best = candidate;
      bestScore = score;
    }
  }
  return best;
}

String _normalize(String value) => value
    .replaceAllMapped(RegExp('([a-z0-9])([A-Z])'), (m) => '${m[1]}_${m[2]}')
    .toLowerCase()
    .replaceAll(RegExp(r'[-.\s]'), '_');

/// Jaro similarity of [a] and [b], from 0 (nothing in common) to 1 (equal).
double jaro(String a, String b) {
  if (a == b) return 1;
  if (a.isEmpty || b.isEmpty) return 0;
  final window = max(0, max(a.length, b.length) ~/ 2 - 1);
  final aMatched = List.filled(a.length, false);
  final bMatched = List.filled(b.length, false);
  var matches = 0;
  for (var i = 0; i < a.length; i++) {
    final end = min(b.length - 1, i + window);
    for (var j = max(0, i - window); j <= end; j++) {
      if (bMatched[j] || a.codeUnitAt(i) != b.codeUnitAt(j)) continue;
      aMatched[i] = bMatched[j] = true;
      matches++;
      break;
    }
  }
  if (matches == 0) return 0;

  var transpositions = 0;
  var j = 0;
  for (var i = 0; i < a.length; i++) {
    if (!aMatched[i]) continue;
    while (!bMatched[j]) {
      j++;
    }
    if (a.codeUnitAt(i) != b.codeUnitAt(j)) transpositions++;
    j++;
  }
  final m = matches.toDouble();
  return (m / a.length + m / b.length + (m - transpositions / 2) / m) / 3;
}
