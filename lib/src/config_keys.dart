import 'utils/suggest.dart';

/// Every setting the plugin reads from `--sentry-define`, the pubspec.yaml
/// `sentry:` block and sentry.properties, in the order help lists them.
const configKeys = [
  'project',
  'org',
  'auth_token',
  'url',
  'url_prefix',
  'release',
  'dist',
  'name',
  'version',
  'upload_debug_symbols',
  'upload_sources',
  'upload_source_maps',
  'upload_proguard',
  'build_path',
  'web_build_path',
  'symbols_path',
  'dart_symbol_map_path',
  'proguard_uuid',
  'proguard_mapping_path',
  'ignore_web_source_paths',
  'legacy_web_symbolication',
  'wait_for_processing',
  'commits',
  'ignore_missing',
  'finalize_release',
  'log_level',
  'bin_dir',
  'bin_path',
  'sentry_cli_cdn_url',
  'sentry_cli_version',
];

/// Settings that only accept `true` or `false`.
const boolConfigKeys = {
  'upload_debug_symbols',
  'upload_sources',
  'upload_source_maps',
  'upload_proguard',
  'legacy_web_symbolication',
  'wait_for_processing',
  'ignore_missing',
  'finalize_release',
};

/// Deprecated names that still work, with the setting that replaces each.
const deprecatedConfigKeys = {
  'upload_native_symbols': 'upload_debug_symbols',
  'include_native_sources': 'upload_sources',
};

bool isKnownConfigKey(String key) =>
    configKeys.contains(key) || deprecatedConfigKeys.containsKey(key);

/// A " Did you mean 'x'?" suffix for an unknown key, or an empty string.
String didYouMean(String key, [Iterable<String> candidates = configKeys]) {
  final match = suggest(key, candidates);
  return match == null ? '' : " Did you mean '$match'?";
}
