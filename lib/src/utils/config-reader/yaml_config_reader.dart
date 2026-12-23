import 'package:yaml/yaml.dart';

import '../log.dart';
import 'config_reader.dart';

class YamlConfigReader implements ConfigReader {
  final YamlMap? _yamlMap;

  YamlConfigReader(YamlMap? yamlMap) : _yamlMap = yamlMap;

  @override
  bool? getBool(String key, {String? deprecatedKey}) {
    return get(key, deprecatedKey, (key) {
      final value = _yamlMap?[key];
      if (value == null || value is bool) return value as bool?;
      final line = _yamlMap!.nodes[key]!.span.start.line + 1;
      throw ExitError(1,
          'Invalid pubspec.yaml at line $line: sentry.$key must be true or false (unquoted).');
    });
  }

  @override
  String? getString(String key, {String? deprecatedKey}) {
    return get(key, deprecatedKey, (key) => (_yamlMap?[key]).toString());
  }

  @override
  List<String>? getList(String key,
      {String? deprecatedKey, bool strict = false}) {
    return get(key, deprecatedKey, (key) {
      final value = _yamlMap?[key];
      if (value is YamlList) {
        return value.map((e) => e.toString()).toList();
      } else if (value is List) {
        return value.map((e) => e.toString()).toList();
      }
      if (strict && value != null) {
        final line = _yamlMap!.nodes[key]!.span.start.line + 1;
        throw ExitError(
            1,
            'Invalid pubspec.yaml at line $line: sentry.$key must be a list, '
            'e.g. [path/one, path/two].');
      }
      return null;
    });
  }

  @override
  bool contains(String key) {
    return _yamlMap?.containsKey(key) ?? false;
  }
}
