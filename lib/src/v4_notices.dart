// Warnings about configuration that v4 removes or changes. Keep every message
// here so the migration guide link can be added in one place.

import 'utils/log.dart';

/// When [replacementSet], [replacement] already wins over [key], so renaming
/// [key] would replace the value in effect. Tell users to drop it instead.
String v4RenamedKey(String key, String replacement,
        {bool replacementSet = false}) =>
    replacementSet
        ? '`$key` is removed in v4. Remove it and keep your `$replacement` '
            'value, which already takes precedence.'
        : '`$key` is removed in v4. Rename it to `$replacement` (same value).';

const v4LegacyWebSymbolication =
    '`legacy_web_symbolication` is removed in v4. Remove the key. '
    'Debug IDs need sentry_flutter 9.1.0+.';

const v4IgnoreMissing = '`ignore_missing` is removed in v4 '
    '(sentry-cli v4 dropped --ignore-missing). Remove the key.';

const v4LogLevelOff = "`log_level: off` isn't accepted in v4. Use `error`.";

const v4FinalizeRelease =
    'In v4, the plugin will no longer finalize releases by default. '
    'Set `finalize_release: true` to keep finalizing releases at build time.';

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
