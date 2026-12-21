// https://stackoverflow.com/a/73564526
import 'package:sentry_dart_plugin/src/utils/config-reader/config_reader.dart';

import 'configuration_log.dart';
import 'utils/log.dart';
import 'v4_notices.dart';

class ConfigurationValues {
  final String? version;
  final String? name;

  final bool? uploadDebugSymbols;
  final bool? uploadSourceMaps;
  final bool? uploadSources;
  final String? project;
  final String? org;
  final String? authToken;
  final String? url;
  final String? urlPrefix;
  final bool? waitForProcessing;
  final String? logLevel;
  final String? release;
  final String? dist;
  final String? buildPath;
  final String? webBuildPath;
  final String? symbolsPath;
  final String? dartSymbolMapPath;
  final bool? uploadProguard;
  final String? proguardUuid;
  final String? proguardMappingPath;
  final List<String>? jvmSourcePaths;
  final String? commits;
  final bool? ignoreMissing;
  final bool? finalizeRelease;
  final String? binDir;
  final String? binPath;
  final String? sentryCliCdnUrl;
  final String? sentryCliVersion;
  final bool? legacyWebSymbolication;
  final List<String>? ignoreWebSourcePaths;

  ConfigurationValues({
    this.version,
    this.name,
    this.uploadDebugSymbols,
    this.uploadSourceMaps,
    this.uploadSources,
    this.project,
    this.org,
    this.authToken,
    this.url,
    this.urlPrefix,
    this.waitForProcessing,
    this.logLevel,
    this.release,
    this.dist,
    this.buildPath,
    this.webBuildPath,
    this.symbolsPath,
    this.dartSymbolMapPath,
    this.uploadProguard,
    this.proguardUuid,
    this.proguardMappingPath,
    this.jvmSourcePaths,
    this.commits,
    this.ignoreMissing,
    this.finalizeRelease,
    this.binDir,
    this.binPath,
    this.sentryCliCdnUrl,
    this.sentryCliVersion,
    this.legacyWebSymbolication,
    this.ignoreWebSourcePaths,
  });

  factory ConfigurationValues.fromArguments(List<String> arguments) {
    Map<String, String> sentryArguments = {};
    for (final arg in arguments) {
      final components = arg.split("=");
      if (components.length < 3) {
        continue;
      }
      if (components[0] != "--sentry-define") {
        continue;
      }
      sentryArguments[components[1]] = components.sublist(2).join('=');
    }
    for (final alias in const {
      'upload_native_symbols': 'upload_debug_symbols',
      'include_native_sources': 'upload_sources',
    }.entries) {
      if (sentryArguments.containsKey(alias.key)) {
        Log.current.warnAlways(v4RenamedKey(alias.key, alias.value,
            replacementSet: sentryArguments.containsKey(alias.value)));
      }
    }
    warnRemovedInV4(sentryArguments.containsKey);
    boolFromString(String? value) {
      return value == "true"
          ? true
          : value == "false"
              ? false
              : null;
    }

    return ConfigurationValues(
      version: sentryArguments['version'],
      name: sentryArguments['name'],
      uploadDebugSymbols: boolFromString(
        sentryArguments['upload_debug_symbols'] ??
            sentryArguments['upload_native_symbols'],
      ),
      uploadSourceMaps: boolFromString(sentryArguments['upload_source_maps']),
      uploadSources: boolFromString(
        sentryArguments['upload_sources'] ??
            sentryArguments['include_native_sources'],
      ),
      project: sentryArguments['project'],
      org: sentryArguments['org'],
      authToken: sentryArguments['auth_token'],
      url: sentryArguments['url'],
      urlPrefix: sentryArguments['url_prefix'],
      waitForProcessing: boolFromString(sentryArguments['wait_for_processing']),
      logLevel: sentryArguments['log_level'],
      release: sentryArguments['release'],
      dist: sentryArguments['dist'],
      buildPath: sentryArguments['build_path'],
      webBuildPath: sentryArguments['web_build_path'],
      symbolsPath: sentryArguments['symbols_path'],
      dartSymbolMapPath: sentryArguments['dart_symbol_map_path'],
      uploadProguard: boolFromString(sentryArguments['upload_proguard']),
      proguardUuid: sentryArguments['proguard_uuid'],
      proguardMappingPath: sentryArguments['proguard_mapping_path'],
      jvmSourcePaths: sentryArguments['jvm_source_paths']
          ?.split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(),
      commits: sentryArguments['commits'],
      ignoreMissing: boolFromString(sentryArguments['ignore_missing']),
      finalizeRelease: boolFromString(sentryArguments['finalize_release']),
      binDir: sentryArguments['bin_dir'],
      binPath: sentryArguments['bin_path'],
      sentryCliCdnUrl: sentryArguments['sentry_cli_cdn_url'],
      sentryCliVersion: sentryArguments['sentry_cli_version'],
      legacyWebSymbolication: boolFromString(
        sentryArguments['legacy_web_symbolication'],
      ),
      ignoreWebSourcePaths: sentryArguments['ignore_web_source_paths']
          ?.split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(),
    );
  }

  factory ConfigurationValues.fromReader(ConfigReader configReader) {
    warnRemovedInV4(configReader.contains);
    return ConfigurationValues(
      version: configReader.getString('version'),
      name: configReader.getString('name'),
      uploadDebugSymbols: configReader.getBool(
        'upload_debug_symbols',
        deprecatedKey: 'upload_native_symbols',
      ),
      uploadSourceMaps: configReader.getBool('upload_source_maps'),
      uploadSources: configReader.getBool(
        'upload_sources',
        deprecatedKey: 'include_native_sources',
      ),
      project: configReader.getString('project'),
      org: configReader.getString('org'),
      authToken: configReader.getString('auth_token'),
      url: configReader.getString('url'),
      urlPrefix: configReader.getString('url_prefix'),
      waitForProcessing: configReader.getBool('wait_for_processing'),
      logLevel: configReader.getString('log_level'),
      release: configReader.getString('release'),
      dist: configReader.getString('dist'),
      buildPath: configReader.getString('build_path'),
      webBuildPath: configReader.getString('web_build_path'),
      symbolsPath: configReader.getString('symbols_path'),
      dartSymbolMapPath: configReader.getString('dart_symbol_map_path'),
      uploadProguard: configReader.getBool('upload_proguard'),
      proguardUuid: configReader.getString('proguard_uuid'),
      proguardMappingPath: configReader.getString('proguard_mapping_path'),
      jvmSourcePaths: configReader.getList('jvm_source_paths', strict: true),
      commits: configReader.getString('commits'),
      ignoreMissing: configReader.getBool('ignore_missing'),
      finalizeRelease: configReader.getBool('finalize_release'),
      binDir: configReader.getString('bin_dir'),
      binPath: configReader.getString('bin_path'),
      sentryCliCdnUrl: configReader.getString('sentry_cli_cdn_url'),
      sentryCliVersion: configReader.getString('sentry_cli_version'),
      legacyWebSymbolication: configReader.getBool('legacy_web_symbolication'),
      ignoreWebSourcePaths: configReader.getList('ignore_web_source_paths'),
    );
  }

  factory ConfigurationValues.fromPlatformEnvironment(
    Map<String, String> environment,
  ) {
    String? envRelease = environment['SENTRY_RELEASE'];
    if (envRelease?.isEmpty ?? false) {
      envRelease = null;
    }
    String? envDist = environment['SENTRY_DIST'];
    if (envDist?.isEmpty ?? false) {
      envDist = null;
    }
    String? envSentryCliCdnUrl = environment['SENTRYCLI_CDNURL'];
    if (envSentryCliCdnUrl?.isEmpty ?? false) {
      envSentryCliCdnUrl = null;
    }
    String? envLogLevel = environment['SENTRY_LOG_LEVEL'];
    if (envLogLevel?.isEmpty ?? false) {
      envLogLevel = null;
    }
    String? envProguardUuid = environment['SENTRY_PROGUARD_UUID'];
    if (envProguardUuid?.isEmpty ?? false) {
      envProguardUuid = null;
    }
    return ConfigurationValues(
      release: envRelease,
      dist: envDist,
      sentryCliCdnUrl: envSentryCliCdnUrl,
      logLevel: envLogLevel,
      proguardUuid: envProguardUuid,
    );
  }

  factory ConfigurationValues.merged({
    required ConfigurationValues platformEnv,
    required ConfigurationValues args,
    required ConfigurationValues file,
    ConfigurationLog? diagnostics,
  }) {
    T? pick<T extends Object>(String key, T? arg, T? fileValue,
        {T? env, String? variable}) {
      final source = diagnostics?.fileSources[key] ?? 'config file';
      if (env != null) {
        final origin = variable == null ? 'environment' : 'env $variable';
        diagnostics?.selected(key, origin);
        if (arg != null) {
          diagnostics?.override(key, env, origin, arg, '--sentry-define');
        }
        if (fileValue != null) {
          diagnostics?.override(key, env, origin, fileValue, source);
        }
        return env;
      }
      if (arg != null) {
        diagnostics?.selected(key, '--sentry-define');
        if (fileValue != null) {
          diagnostics?.override(key, arg, '--sentry-define', fileValue, source);
        }
        return arg;
      }
      if (fileValue != null) diagnostics?.selected(key, source);
      return fileValue;
    }

    return ConfigurationValues(
      version: pick('version', args.version, file.version),
      name: pick('name', args.name, file.name),
      uploadDebugSymbols: pick('upload_debug_symbols', args.uploadDebugSymbols,
          file.uploadDebugSymbols),
      uploadSourceMaps: pick(
          'upload_source_maps', args.uploadSourceMaps, file.uploadSourceMaps),
      uploadSources:
          pick('upload_sources', args.uploadSources, file.uploadSources),
      project: pick('project', args.project, file.project),
      org: pick('org', args.org, file.org),
      authToken: pick('auth_token', args.authToken, file.authToken),
      url: pick('url', args.url, file.url),
      urlPrefix: pick('url_prefix', args.urlPrefix, file.urlPrefix),
      waitForProcessing: pick('wait_for_processing', args.waitForProcessing,
          file.waitForProcessing),
      logLevel: pick('log_level', args.logLevel, file.logLevel,
          env: platformEnv.logLevel, variable: 'SENTRY_LOG_LEVEL'),
      release: pick('release', args.release, file.release,
          env: platformEnv.release, variable: 'SENTRY_RELEASE'),
      dist: pick('dist', args.dist, file.dist,
          env: platformEnv.dist, variable: 'SENTRY_DIST'),
      buildPath: pick('build_path', args.buildPath, file.buildPath),
      webBuildPath:
          pick('web_build_path', args.webBuildPath, file.webBuildPath),
      symbolsPath: pick('symbols_path', args.symbolsPath, file.symbolsPath),
      dartSymbolMapPath: pick('dart_symbol_map_path', args.dartSymbolMapPath,
          file.dartSymbolMapPath,
          env: platformEnv.dartSymbolMapPath),
      uploadProguard:
          pick('upload_proguard', args.uploadProguard, file.uploadProguard),
      proguardUuid: pick('proguard_uuid', args.proguardUuid, file.proguardUuid,
          env: platformEnv.proguardUuid, variable: 'SENTRY_PROGUARD_UUID'),
      proguardMappingPath: pick('proguard_mapping_path',
          args.proguardMappingPath, file.proguardMappingPath),
      jvmSourcePaths:
          pick('jvm_source_paths', args.jvmSourcePaths, file.jvmSourcePaths),
      commits: pick('commits', args.commits, file.commits),
      ignoreMissing:
          pick('ignore_missing', args.ignoreMissing, file.ignoreMissing),
      finalizeRelease:
          pick('finalize_release', args.finalizeRelease, file.finalizeRelease),
      binDir: pick('bin_dir', args.binDir, file.binDir),
      binPath: pick('bin_path', args.binPath, file.binPath),
      sentryCliCdnUrl: pick(
          'sentry_cli_cdn_url', args.sentryCliCdnUrl, file.sentryCliCdnUrl,
          env: platformEnv.sentryCliCdnUrl, variable: 'SENTRYCLI_CDNURL'),
      sentryCliVersion: pick(
          'sentry_cli_version', args.sentryCliVersion, file.sentryCliVersion),
      legacyWebSymbolication: pick('legacy_web_symbolication',
          args.legacyWebSymbolication, file.legacyWebSymbolication),
      ignoreWebSourcePaths: pick('ignore_web_source_paths',
          args.ignoreWebSourcePaths, file.ignoreWebSourcePaths),
    );
  }
}
