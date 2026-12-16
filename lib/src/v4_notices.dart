// Warnings about configuration that v4 removes or changes. Keep every message
// here so the migration guide link can be added in one place.

import 'utils/log.dart';

String v4RenamedKey(String key, String replacement) =>
    '`$key` is removed in v4. Rename it to `$replacement` (same value).';

const v4LegacyWebSymbolication =
    '`legacy_web_symbolication` is removed in v4. Remove the key. '
    'Debug IDs need sentry_flutter 9.1.0+.';

const v4IgnoreMissing = '`ignore_missing` is removed in v4 '
    '(sentry-cli v4 dropped --ignore-missing). Remove the key.';

const v4LogLevelOff = "`log_level: off` isn't accepted in v4. Use `error`.";

/// Names only the release keys that are unset, so following it keeps the
/// values users already chose.
String v4ReleaseNotice({
  required bool finalizeReleaseUnset,
  required bool commitsUnset,
}) {
  final missing = [
    if (finalizeReleaseUnset) '`finalize_release: true`',
    if (commitsUnset) '`commits: auto`',
  ].join(' and ');
  final keep = finalizeReleaseUnset && commitsUnset
      ? ''
      : ' keep the values you already set,';
  return 'In v4, creating a release, finalizing it and associating commits '
      "become opt-in, and an explicit `release` (or `SENTRY_RELEASE`) is "
      "required when they're on. To keep today's behavior, set $missing now,"
      '$keep and add `create_release: true` when you upgrade.';
}

/// Warns about keys that v4 removes without a replacement, whatever their
/// value.
void warnRemovedInV4(bool Function(String key) contains) {
  if (contains('legacy_web_symbolication')) {
    Log.current.warnAlways(v4LegacyWebSymbolication);
  }
  if (contains('ignore_missing')) {
    Log.current.warnAlways(v4IgnoreMissing);
  }
}
