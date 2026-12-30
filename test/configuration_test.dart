import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:sentry_dart_plugin/src/configuration.dart';
import 'package:sentry_dart_plugin/src/configuration_values.dart';
import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:sentry_dart_plugin/src/utils/log.dart';
import 'package:sentry_dart_plugin/src/utils/sentry_cli_args.dart';
import 'package:sentry_dart_plugin/src/v4_notices.dart';
import 'package:test/test.dart';

import 'utils/config_file_type.dart';
import 'utils/config_formatter.dart';
import 'utils/config_writer.dart';

void main() {
  group('loadConfiguration', () {
    late Fixture fixture;

    setUp(() {
      final fs = MemoryFileSystem.test();
      fs.currentDirectory = fs.directory('/subdir')..createSync();
      injector.registerSingleton<FileSystem>(() => fs, override: true);
      fixture = Fixture(fs);
    });

    test("takes values from platform env config", () {
      final platformEnvConfig = ConfigurationValues(
        release: 'release-platformEnv-config',
        dist: 'dist-platformEnv-config',
        sentryCliCdnUrl: 'sentryCliCdnUrl-platformEnv-config',
        proguardUuid: 'proguardUuid-platformEnv-config',
      );
      final argsConfig = ConfigurationValues(
        release: 'release-args-config',
        dist: 'dist-args-config',
        sentryCliCdnUrl: 'sentryCliCdnUrl-args-config',
        proguardUuid: 'proguardUuid-args-config',
      );
      final fileConfig = ConfigurationValues(
        release: 'release-file-config',
        dist: 'dist-file-config',
        sentryCliCdnUrl: 'sentryCliCdnUrl-file-config',
        proguardUuid: 'proguardUuid-file-config',
      );

      final sut = fixture.getSut(
        platformEnvConfig: platformEnvConfig,
        argsConfig: argsConfig,
        fileConfig: fileConfig,
      );

      expect(sut.release, 'release-platformEnv-config');
      expect(sut.dist, 'dist-platformEnv-config');
      expect(sut.sentryCliCdnUrl, 'sentryCliCdnUrl-platformEnv-config');
      expect(sut.proguardUuid, 'proguardUuid-platformEnv-config');
    });

    ConfigurationValues destination(String source) => ConfigurationValues(
          project: '$source-project',
          org: '$source-org',
          authToken: '$source-token',
          url: 'https://$source.example.com',
        );

    test('environment overrides CLI and file destinations and tokens', () {
      final sut = fixture.getSut(
        platformEnvConfig: ConfigurationValues.fromPlatformEnvironment({
          'SENTRY_PROJECT': 'env-project',
          'SENTRY_ORG': 'env-org',
          'SENTRY_AUTH_TOKEN': 'env-token',
          'SENTRY_URL': 'https://env.example.com',
        }),
        argsConfig: destination('arg'),
        fileConfig: destination('file'),
      );

      expect(sut.project, 'env-project');
      expect(sut.org, 'env-org');
      expect(sut.authToken, 'env-token');
      expect(sut.url, 'https://env.example.com');
      expect(sut.baseArgs(), ['--url', 'https://env.example.com']);
      expect(sut.cliEnvironment(), {'SENTRY_AUTH_TOKEN': 'env-token'});
    });

    test('empty environment values fall back to defines and files', () {
      final sut = fixture.getSut(
        platformEnvConfig: ConfigurationValues.fromPlatformEnvironment({
          'SENTRY_PROJECT': '',
          'SENTRY_ORG': '',
          'SENTRY_AUTH_TOKEN': '',
          'SENTRY_URL': '',
        }),
        argsConfig:
            ConfigurationValues(project: 'arg-project', authToken: 'arg-token'),
        fileConfig: destination('file'),
      );

      expect(sut.project, 'arg-project');
      expect(sut.org, 'file-org');
      expect(sut.authToken, 'arg-token');
      expect(sut.url, 'https://file.example.com');
      expect(sut.baseArgs(), ['--url', 'https://file.example.com']);
      expect(sut.cliEnvironment(), {'SENTRY_AUTH_TOKEN': 'arg-token'});
    });

    test('environment alone supplies the required CLI settings', () {
      final sut = fixture.getSut(
        platformEnvConfig: ConfigurationValues.fromPlatformEnvironment({
          'SENTRY_PROJECT': 'env-project',
          'SENTRY_ORG': 'env-org',
          'SENTRY_AUTH_TOKEN': 'env-token',
        }),
        argsConfig: ConfigurationValues(),
        fileConfig: ConfigurationValues(),
      );

      expect(sut.validateConfigValues(), isTrue);
    });

    test("takes values from args config", () {
      final platformEnvConfig = ConfigurationValues();
      final argsConfig = ConfigurationValues(
        version: 'version-args-config',
        name: 'name-args-config',
        uploadDebugSymbols: true,
        uploadSourceMaps: true,
        uploadSources: true,
        project: 'project-args-config',
        org: 'org-args-config',
        authToken: 'auth_token-args-config',
        url: 'url-args-config',
        dartSymbolMapPath: 'args-dart-symbol-map.json',
        uploadProguard: false,
        proguardUuid: 'proguardUuid-args-config',
        proguardMappingPath: 'proguardMappingPath-args-config',
        urlPrefix: 'url-prefix-args-config',
        waitForProcessing: true,
        logLevel: 'warning',
        release: 'release-args-config',
        dist: 'dist-args-config',
        buildPath: 'build_path-args-config',
        webBuildPath: 'web_build_path-args-config',
        symbolsPath: 'symbols_path-args-config',
        commits: 'commits-args-config',
        ignoreMissing: true,
        finalizeRelease: false,
        binDir: 'binDir-args-config',
        binPath: 'binPath-args-config',
        sentryCliCdnUrl: 'sentryCliCdnUrl-args-config',
        sentryCliVersion: '1.0.0-args-config',
        legacyWebSymbolication: true,
        ignoreWebSourcePaths: ['some/', '**/*.js'],
      );
      final fileConfig = ConfigurationValues(
        version: 'version-file-config',
        name: 'name-file-config',
        uploadDebugSymbols: false,
        uploadSourceMaps: false,
        uploadSources: false,
        project: 'project-file-config',
        org: 'org-file-config',
        authToken: 'auth_token-file-config',
        url: 'url-file-config',
        dartSymbolMapPath: 'file-dart-symbol-map.json',
        uploadProguard: true,
        proguardUuid: 'proguardUuid-file-config',
        proguardMappingPath: 'proguardMappingPath-file-config',
        urlPrefix: 'url-prefix-file-config',
        waitForProcessing: false,
        logLevel: 'debug',
        release: 'release-file-config',
        dist: 'dist-file-config',
        buildPath: 'build_path-file-config',
        webBuildPath: 'web_build_path-file-config',
        symbolsPath: 'symbols_path-args-config',
        commits: 'commits-file-config',
        ignoreMissing: false,
        finalizeRelease: true,
        binDir: 'binDir-file-config',
        binPath: 'binPath-file-config',
        sentryCliCdnUrl: 'sentryCliCdnUrl-file-config',
        sentryCliVersion: '1.0.0-file-config',
        legacyWebSymbolication: false,
        ignoreWebSourcePaths: ['some-other/'],
      );

      final sut = fixture.getSut(
        platformEnvConfig: platformEnvConfig,
        argsConfig: argsConfig,
        fileConfig: fileConfig,
      );

      expect(sut.name, 'name-args-config');
      expect(sut.version, 'version-args-config');
      expect(sut.uploadDebugSymbols, isTrue);
      expect(sut.uploadSourceMaps, isTrue);
      expect(sut.uploadSources, isTrue);
      expect(sut.project, 'project-args-config');
      expect(sut.org, 'org-args-config');
      expect(sut.authToken, 'auth_token-args-config');
      expect(sut.url, 'url-args-config');
      expect(sut.dartSymbolMapPath, 'args-dart-symbol-map.json');
      expect(sut.uploadProguard, isFalse);
      expect(sut.proguardUuid, 'proguardUuid-args-config');
      expect(sut.proguardMappingPath, 'proguardMappingPath-args-config');
      expect(sut.urlPrefix, 'url-prefix-args-config');
      expect(sut.waitForProcessing, isTrue);
      expect(sut.logLevel, 'warning');
      expect(sut.release, 'release-args-config');
      expect(sut.dist, 'dist-args-config');
      expect(sut.buildFilesFolder, 'build_path-args-config');
      expect(sut.symbolsFolder, 'symbols_path-args-config');
      expect(
        sut.webBuildFilesFolder,
        fixture.fs.path.join(
          sut.buildFilesFolder,
          'web_build_path-args-config',
        ),
      );
      expect(sut.commits, 'commits-args-config');
      expect(sut.ignoreMissing, isTrue);
      expect(sut.finalizeRelease, isFalse);
      expect(sut.binDir, 'binDir-args-config');
      expect(sut.binPath, 'binPath-args-config');
      expect(sut.sentryCliCdnUrl, 'sentryCliCdnUrl-args-config');
      expect(sut.sentryCliVersion, '1.0.0-args-config');
      expect(sut.legacyWebSymbolication, isTrue);
      expect(sut.ignoreWebSourcePaths, ['some/', '**/*.js']);
    });

    test("takes values from file config", () {
      final platformEnvConfig = ConfigurationValues();
      final argsConfig = ConfigurationValues();
      final fileConfig = ConfigurationValues(
        version: 'version-file-config',
        name: 'name-file-config',
        uploadDebugSymbols: false,
        uploadSourceMaps: true,
        uploadSources: true,
        project: 'project-file-config',
        org: 'org-file-config',
        authToken: 'auth_token-file-config',
        url: 'url-file-config',
        dartSymbolMapPath: 'file-dart-symbol-map.json',
        uploadProguard: false,
        proguardUuid: 'proguardUuid-file-config',
        proguardMappingPath: 'proguardMappingPath-file-config',
        urlPrefix: 'url-prefix-file-config',
        waitForProcessing: true,
        logLevel: 'debug',
        release: 'release-file-config',
        dist: 'dist-file-config',
        buildPath: 'build_path-file-config',
        webBuildPath: 'web_build_path-file-config',
        symbolsPath: 'symbols_path-args-config',
        commits: 'commits-file-config',
        ignoreMissing: true,
        finalizeRelease: false,
        binDir: 'binDir-file-config',
        binPath: 'binPath-file-config',
        sentryCliCdnUrl: 'sentryCliCdnUrl-file-config',
        sentryCliVersion: '1.0.0-file-config',
        legacyWebSymbolication: true,
        ignoreWebSourcePaths: ['some/', '**/*.js'],
      );

      final sut = fixture.getSut(
        argsConfig: argsConfig,
        fileConfig: fileConfig,
        platformEnvConfig: platformEnvConfig,
      );

      expect(sut.name, 'name-file-config');
      expect(sut.version, 'version-file-config');

      expect(sut.uploadDebugSymbols, isFalse);
      expect(sut.uploadSourceMaps, isTrue);
      expect(sut.uploadSources, isTrue);
      expect(sut.project, 'project-file-config');
      expect(sut.org, 'org-file-config');
      expect(sut.authToken, 'auth_token-file-config');
      expect(sut.url, 'url-file-config');
      expect(sut.dartSymbolMapPath, 'file-dart-symbol-map.json');
      expect(sut.uploadProguard, isFalse);
      expect(sut.proguardUuid, 'proguardUuid-file-config');
      expect(sut.proguardMappingPath, 'proguardMappingPath-file-config');
      expect(sut.urlPrefix, 'url-prefix-file-config');
      expect(sut.waitForProcessing, isTrue);
      expect(sut.logLevel, 'debug');
      expect(sut.release, 'release-file-config');
      expect(sut.dist, 'dist-file-config');
      expect(sut.buildFilesFolder, 'build_path-file-config');
      expect(sut.symbolsFolder, 'symbols_path-args-config');
      expect(
        sut.webBuildFilesFolder,
        fixture.fs.path
            .join(sut.buildFilesFolder, 'web_build_path-file-config'),
      );
      expect(sut.commits, 'commits-file-config');
      expect(sut.ignoreMissing, isTrue);
      expect(sut.finalizeRelease, isFalse);
      expect(sut.binDir, 'binDir-file-config');
      expect(sut.binPath, 'binPath-file-config');
      expect(sut.sentryCliCdnUrl, 'sentryCliCdnUrl-file-config');
      expect(sut.sentryCliVersion, '1.0.0-file-config');
      expect(sut.legacyWebSymbolication, isTrue);
      expect(sut.ignoreWebSourcePaths, ['some/', '**/*.js']);
    });

    test("falls back to default values", () {
      final envConfig = ConfigurationValues();
      final fileConfig = ConfigurationValues();
      final platformEnvConfig = ConfigurationValues();

      final sut = fixture.getSut(
        argsConfig: envConfig,
        fileConfig: fileConfig,
        platformEnvConfig: platformEnvConfig,
      );

      expect(sut.name, 'name-pubspec-config');
      expect(sut.version, 'version-pubspec-config');
      expect(sut.uploadDebugSymbols, isTrue);
      expect(sut.uploadSourceMaps, isFalse);
      expect(sut.uploadSources, isFalse);
      expect(sut.dartSymbolMapPath, isNull);
      expect(sut.uploadProguard, isTrue);
      expect(sut.proguardUuid, isNull);
      expect(sut.proguardMappingPath, isNull);
      expect(sut.commits, 'auto');
      expect(sut.ignoreMissing, isFalse);
      expect(sut.finalizeRelease, isTrue);
      expect(sut.buildFilesFolder, 'build');
      expect(sut.symbolsFolder, Configuration.defaultSymbolsFolder);
      expect(
        sut.webBuildFilesFolder,
        fixture.fs.path.join(sut.buildFilesFolder, 'web'),
      );
      expect(sut.waitForProcessing, isFalse);
      expect(sut.binDir, '.dart_tool/pub/bin/sentry_dart_plugin');
      expect(
        sut.sentryCliCdnUrl,
        'https://downloads.sentry-cdn.com/sentry-cli',
      );
      expect(sut.legacyWebSymbolication, isFalse);
      expect(sut.ignoreWebSourcePaths, []);
    });

    test("treats empty symbols_path as the default symbols folder", () {
      final fileConfig = ConfigurationValues();
      final platformEnvConfig = ConfigurationValues();
      final argsConfig = ConfigurationValues(symbolsPath: '');

      final sut = fixture.getSut(
        argsConfig: argsConfig,
        fileConfig: fileConfig,
        platformEnvConfig: platformEnvConfig,
      );

      expect(sut.symbolsFolder, Configuration.defaultSymbolsFolder);
    });

    test('warns about SENTRY_LOG_LEVEL=off', () async {
      final errors = StringBuffer();
      await Log(output: StringBuffer(), diagnostics: errors).run(() async {
        fixture.getSut(
          platformEnvConfig: ConfigurationValues.fromPlatformEnvironment(
              {'SENTRY_LOG_LEVEL': 'off'}),
          argsConfig: ConfigurationValues(),
          fileConfig:
              ConfigurationValues(finalizeRelease: true, commits: 'auto'),
        );
      });
      expect(errors.toString().trim().split('\n'), ['Warning: $v4LogLevelOff']);
    });

    for (final entry in {null: false, '': false, 'symbols': true}.entries) {
      test(
          'symbolsPathIsExplicit is ${entry.value} '
          'for symbols_path ${entry.key == null ? 'unset' : "'${entry.key}'"}',
          () {
        final sut = fixture.getSut(
          argsConfig: ConfigurationValues(symbolsPath: entry.key),
          fileConfig: ConfigurationValues(),
          platformEnvConfig: ConfigurationValues(),
        );

        expect(sut.symbolsPathIsExplicit, entry.value);
      });
    }
  });
}

class Fixture {
  Fixture(this.fs);

  FileSystem fs;

  Configuration getSut({
    required ConfigurationValues platformEnvConfig,
    required ConfigurationValues argsConfig,
    required ConfigurationValues fileConfig,
  }) {
    final pubspecConfig = ConfigFormatter.formatConfig(
      '',
      ConfigFileType.pubspecYaml,
      null,
    );
    final writer = ConfigWriter(
      fs,
      'name-pubspec-config',
    );
    writer.write(
        'version-pubspec-config', ConfigFileType.pubspecYaml, pubspecConfig);

    final configuration = Configuration();
    configuration.loadConfig(
      platformEnvConfig: platformEnvConfig,
      argsConfig: argsConfig,
      fileConfig: fileConfig,
    );
    return configuration;
  }
}
