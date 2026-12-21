import 'config_reader.dart';

class FallbackConfigReader implements ConfigReader {
  FallbackConfigReader(this._configReader, this._fallbackConfigReader,
      {this.sources});

  final Map<String, String>? sources;

  final ConfigReader? _configReader;
  final ConfigReader? _fallbackConfigReader;

  T? _read<T>(String key, T? Function(ConfigReader) read) {
    final primary = _configReader;
    final value = primary == null ? null : read(primary);
    if (value != null) {
      sources?[key] = 'pubspec.yaml';
      return value;
    }
    final fallback = _fallbackConfigReader;
    final result = fallback == null ? null : read(fallback);
    if (result != null) sources?[key] = 'sentry.properties';
    return result;
  }

  @override
  bool? getBool(String key, {String? deprecatedKey}) {
    return _read(
        key, (reader) => reader.getBool(key, deprecatedKey: deprecatedKey));
  }

  @override
  String? getString(String key, {String? deprecatedKey}) {
    return _read(
        key, (reader) => reader.getString(key, deprecatedKey: deprecatedKey));
  }

  @override
  List<String>? getList(String key,
      {String? deprecatedKey, bool strict = false}) {
    return _read(
        key,
        (reader) =>
            reader.getList(key, deprecatedKey: deprecatedKey, strict: strict));
  }

  @override
  bool contains(String key) {
    return (_configReader?.contains(key) ?? false) ||
        (_fallbackConfigReader?.contains(key) ?? false);
  }
}
