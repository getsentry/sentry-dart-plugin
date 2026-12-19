import 'package:properties/properties.dart';
import 'package:sentry_dart_plugin/src/utils/config-reader/fallback_config_reader.dart';
import 'package:yaml/yaml.dart';
import 'package:file/file.dart';

import '../../config_keys.dart';
import '../../v4_notices.dart';
import '../injector.dart';
import '../log.dart';
import 'no_op_config_reader.dart';
import 'properties_config_reader.dart';
import 'yaml_config_reader.dart';

abstract class ConfigReader {
  String? getString(String key, {String? deprecatedKey});
  bool? getBool(String key, {String? deprecatedKey});
  List<String>? getList(String key, {String? deprecatedKey});
  bool contains(String key);

  /// This factory will try to load both pubspec.yaml and sentry.properties.
  /// If a sentry config key doesn't exist on pubspec.yaml it will use sentry.properties as fallback.
  factory ConfigReader(
      {Map<dynamic, dynamic>? pubspec, Map<String, String>? sources}) {
    YamlConfigReader? pubspecReader;

    Log.current
        .debug('Searching for pubspec.yaml or sentry.properties config...');

    pubspec ??= getPubspec();
    final sentryConfig = pubspec['sentry'];
    if (sentryConfig != null && sentryConfig is! YamlMap) {
      throw ExitError(
          1,
          'Invalid pubspec.yaml: sentry must be a YAML mapping. '
          'Indent the plugin settings under the sentry key.');
    }
    if (sentryConfig is YamlMap) {
      Log.current.debug('Found config from pubspec.yaml');
      for (final key in sentryConfig.keys) {
        if (!isKnownConfigKey('$key')) {
          final line = sentryConfig.nodes[key]!.span.start.line + 1;
          Log.current.warn("Ignoring unknown key 'sentry.$key' in pubspec.yaml "
              'at line $line.${didYouMean('$key')}');
        }
      }
      pubspecReader = YamlConfigReader(sentryConfig);
    }

    PropertiesConfigReader? propertiesReader;

    final propertiesFile = injector.get<FileSystem>().file("sentry.properties");
    if (propertiesFile.existsSync()) {
      Log.current.debug('Found config from sentry.properties');
      // Loads properties class via string as there are issues loading the file
      // from path if run in the test suite
      final properties =
          Properties.fromString(propertiesFile.readAsStringSync());
      // Dotted keys such as defaults.org belong to sentry-cli.
      for (final key in properties.keys) {
        if (!key.contains('.') && !isKnownConfigKey(key)) {
          Log.current.warn("Ignoring unknown key '$key' in sentry.properties."
              '${didYouMean(key)}');
        }
      }
      propertiesReader = PropertiesConfigReader(properties);
    }

    if (pubspecReader == null && propertiesReader == null) {
      Log.current.debug(
          'No file config found. Reading values from arguments or environment.');
      return NoOpConfigReader();
    } else {
      return FallbackConfigReader(pubspecReader, propertiesReader,
          sources: sources);
    }
  }

  static Map<dynamic, dynamic> getPubspec() {
    final file = injector.get<FileSystem>().file("pubspec.yaml");
    if (!file.existsSync()) {
      Log.current.error("Pubspec not found: ${file.absolute.path}");
      return {};
    }
    final pubspecString = file.readAsStringSync();
    try {
      final pubspec = loadYaml(pubspecString);
      if (pubspec is! YamlMap) {
        throw ExitError(1,
            'pubspec.yaml must be a YAML mapping with keys such as name and version.');
      }
      return pubspec;
    } on YamlException catch (e) {
      final line = e.span?.start.line;
      throw ExitError(1,
          'Invalid YAML in pubspec.yaml${line == null ? '' : ' at line ${line + 1}'}.');
    }
  }
}

extension Config on ConfigReader {
  T? get<T>(
      String name, String? deprecatedName, T? Function(String key) resolve) {
    if (deprecatedName != null && contains(deprecatedName)) {
      Log.current.warnAlways(
          v4RenamedKey(deprecatedName, name, replacementSet: contains(name)));
    }
    if (contains(name)) {
      return resolve(name);
    } else if (deprecatedName != null && contains(deprecatedName)) {
      return resolve(deprecatedName);
    } else {
      return null;
    }
  }
}
