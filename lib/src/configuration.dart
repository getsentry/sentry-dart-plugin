import 'dart:async';
import 'dart:io';

import 'package:file/file.dart';
import 'package:process/process.dart';
import 'package:system_info2/system_info2.dart';

import 'cli/host_platform.dart';
import 'cli/setup.dart';
import 'configuration_values.dart';
import 'configuration_log.dart';
import 'release_detection/app_metadata.dart';
import 'release_detection/release_detector.dart';
import 'utils/config-reader/config_reader.dart';
import 'utils/injector.dart';
import 'utils/log.dart';
import 'v4_notices.dart';

class Configuration {
  static const String defaultSymbolsFolder = '.';

  late final FileSystem _fs = injector.get<FileSystem>();

  /// The Build folder, defaults `build`.
  late String buildFilesFolder;

  /// Whether to upload debug symbols, defaults to true
  late bool uploadDebugSymbols;

  /// Missing symbols warrant a warning when the build requested them explicitly.
  late bool debugSymbolsRequested;

  /// Whether to upload source maps, defaults to false
  late bool uploadSourceMaps;

  /// Whether to upload source code, defaults to false
  late bool uploadSources;

  /// Wait for processing or not, defaults to false
  late bool waitForProcessing;

  /// The project name, or set via env. var. SENTRY_PROJECT
  late String? project;

  /// The Org slug, or set via env. var. SENTRY_ORG
  late String? org;

  /// The Auth token, or set via env. var. SENTRY_AUTH_TOKEN
  late String? authToken;

  /// The url, or set via env. var. SENTRY_URL
  late String? url;

  /// Null selects the plugin summary and leaves sentry-cli at its default.
  late String? logLevel;

  // the Sentry CLI path, defaults to the assets folder
  late String? cliPath;

  /// The Apps release name, defaults to 'name@version+buildNumber' from SENTRY_RELEASE env. variable, arguments or pubspec.
  /// Example, name: 'my_app', version: 2.0.0+1, in this case the release is my_app@2.0.0+1
  /// This field has precedence over the [name] from pubspec
  /// If this field has a build number, it has precedence over the [version]'s build number from pubspec
  late String? release;

  /// The Apps dist/build number, taken from SENTRY_DIST env. variable, arguments or pubspec.
  /// If provided, it will override the build number from [version]
  late String? dist;

  /// The Apps version, defaults to [version] from pubspec
  /// Example, version: 2.0.0+1, in this case the version is 2.0.0+1
  /// Null when neither the configuration nor pubspec.yaml sets one.
  String? version;

  /// The Apps name, defaults to [name] from pubspec
  String? name;

  bool _nameConfigured = false;
  bool _versionConfigured = false;

  /// The app identity read from the Android or iOS build outputs, which
  /// replaces the `pubspec.yaml` defaults.
  AppMetadata? _detectedApp;

  /// the Web Build folder, defaults to `web`.
  /// Relative to the [buildFilesFolder] so the default resolves to `build/web`.
  late String webBuildFilesFolder;
  late String _webBuildPath;

  /// The directory passed to `--split-debug-info`, defaults to '.'
  late String symbolsFolder;

  /// Whether `symbols_path` was set, rather than left at
  /// [defaultSymbolsFolder].
  bool symbolsPathIsExplicit = false;

  /// Explicit path to the Dart obfuscation map file. Optional.
  late String? dartSymbolMapPath;

  /// Whether to upload the Android ProGuard/R8 mapping files, defaults to true.
  /// Each one is uploaded under the UUID of its R8 map ID (`# pg_map_id`).
  late bool uploadProguard;

  /// A UUID to upload the ProGuard/R8 mapping under instead of the one derived
  /// from its R8 map ID, or set via env. var. SENTRY_PROGUARD_UUID. Optional.
  /// It must match the UUID the app reports at runtime
  /// (`SentryFlutterOptions.proguardUuid`), so it has to be chosen before the
  /// build.
  late String? proguardUuid;

  /// Explicit path to the ProGuard/R8 mapping file. Optional. Defaults to every
  /// `mapping.txt` found under `<build_path>/app/outputs/mapping/`.
  late String? proguardMappingPath;

  /// The URL prefix, defaults to null
  late String? urlPrefix;

  /// Associate commits with the release. Defaults to `auto` which will discover
  /// commits from the current project and compare them with the ones associated
  /// to the previous release. See docs for other options:
  /// https://docs.sentry.io/product/cli/releases/#sentry-cli-commit-integration
  /// Set to `false` to disable this feature completely.
  late String commits;

  /// Dealing With Missing Commits
  /// There are scenarios in which your repositories may be missing commits previously used in the release.
  /// https://docs.sentry.io/product/cli/releases/#dealing-with-missing-commits
  late bool ignoreMissing;

  /// Whether to finalize the release after the other steps, defaults to true.
  /// Set to `false` to finalize the release yourself, for example when the
  /// build goes live rather than when it is built.
  late bool finalizeRelease;

  /// The directory where the Sentry CLI binary is downloaded to. Defaults to
  /// `.dart_tool/pub/bin/sentry_dart_plugin`.
  late String binDir;

  /// An alternative path to the Sentry CLI (`sentry`, v4 or newer). If
  /// provided, the CLI will not be downloaded. Please make sure to use the
  /// matching version.
  late String? binPath;

  /// Place to download the Sentry CLI from. Defaults to
  /// `https://downloads.sentry-cdn.com/sentry-cli`.
  late String sentryCliCdnUrl;

  /// Override the Sentry CLI version that should be downloaded. Only v4 and
  /// newer are supported.
  late String? sentryCliVersion;

  /// Whether to use legacy web symbolication. Defaults to `false`.
  late bool legacyWebSymbolication;

  /// Glob patterns for web source paths to ignore during source map upload.
  /// Defaults to an empty list (no paths ignored).
  late List<String> ignoreWebSourcePaths;

  /// Loads the configuration values. Reads files only: call [prepareCli]
  /// after [validateConfigValues] to download and check sentry-cli.
  Future<void> getConfigValues(ConfigurationValues argsConfig) async {
    final diagnostics = ConfigurationLog();
    final pubspec = ConfigReader.getPubspec();
    loadConfig(
      pubspec: pubspec,
      diagnostics: diagnostics,
      argsConfig: argsConfig,
      fileConfig: ConfigurationValues.fromReader(
          ConfigReader(pubspec: pubspec, sources: diagnostics.fileSources)),
      platformEnvConfig: ConfigurationValues.fromPlatformEnvironment(
        Platform.environment,
      ),
    );

    Log.current.configure(
        logLevel, authToken ?? Platform.environment['SENTRY_AUTH_TOKEN']);
    await detectRelease();
    if (Log.current.verbose) _logResolved(diagnostics);
  }

  void loadConfig({
    required ConfigurationValues argsConfig,
    required ConfigurationValues fileConfig,
    required ConfigurationValues platformEnvConfig,
    ConfigurationLog? diagnostics,
    Map<dynamic, dynamic>? pubspec,
  }) {
    pubspec ??= ConfigReader.getPubspec();

    final configValues = ConfigurationValues.merged(
      diagnostics: diagnostics,
      args: argsConfig,
      file: fileConfig,
      platformEnv: platformEnvConfig,
    );

    if (fileConfig.name == null &&
        argsConfig.name != null &&
        pubspec['name'] != null) {
      diagnostics?.override('name', argsConfig.name!, '--sentry-define',
          pubspec['name'], 'pubspec.yaml');
    }
    if (fileConfig.version == null &&
        argsConfig.version != null &&
        pubspec['version'] != null) {
      diagnostics?.override('version', argsConfig.version!, '--sentry-define',
          pubspec['version'], 'pubspec.yaml');
    }
    if (configValues.logLevel?.toLowerCase() == 'off') {
      Log.current.warnAlways(v4LogLevelOff);
    }
    if (configValues.finalizeRelease == null) {
      Log.current.warnAlways(v4FinalizeRelease);
    }

    release = configValues.release;
    dist = configValues.dist;
    version = configValues.version ?? pubspec['version']?.toString();
    name = configValues.name ?? pubspec['name']?.toString();
    _nameConfigured = configValues.name != null;
    _versionConfigured = configValues.version != null;
    _detectedApp = null;
    uploadDebugSymbols = configValues.uploadDebugSymbols ?? true;
    debugSymbolsRequested = configValues.uploadDebugSymbols == true ||
        (configValues.symbolsPath?.isNotEmpty ?? false);
    uploadSourceMaps = configValues.uploadSourceMaps ?? false;
    uploadSources = configValues.uploadSources ?? false;
    commits = configValues.commits ?? 'auto';
    ignoreMissing = configValues.ignoreMissing ?? false;
    finalizeRelease = configValues.finalizeRelease ?? true;

    buildFilesFolder = configValues.buildPath ?? 'build';
    // uploading JS and Map files need to have the correct folder structure
    // otherwise symbolication fails, the default path for the web build folder is web
    // but can be customized so making it flexible.
    _webBuildPath = configValues.webBuildPath ?? 'web';
    webBuildFilesFolder = _fs.path.join(buildFilesFolder, _webBuildPath);
    final symbolsPath = configValues.symbolsPath;
    if (symbolsPath?.isEmpty == true) {
      diagnostics?.selected('symbols_path', 'default');
    }
    symbolsPathIsExplicit = symbolsPath != null && symbolsPath.isNotEmpty;
    symbolsFolder = symbolsPathIsExplicit ? symbolsPath! : defaultSymbolsFolder;
    dartSymbolMapPath = configValues.dartSymbolMapPath;
    uploadProguard = configValues.uploadProguard ?? true;
    proguardUuid = configValues.proguardUuid;
    proguardMappingPath = configValues.proguardMappingPath;

    project = configValues.project; // or env. var. SENTRY_PROJECT
    org = configValues.org; // or env. var. SENTRY_ORG
    waitForProcessing = configValues.waitForProcessing ?? false;
    authToken = configValues.authToken; // or env. var. SENTRY_AUTH_TOKEN
    url = configValues.url; // or env. var. SENTRY_URL
    urlPrefix = configValues.urlPrefix;
    logLevel = configValues.logLevel; // or env. var. SENTRY_LOG_LEVEL
    binDir = configValues.binDir ?? '.dart_tool/pub/bin/sentry_dart_plugin';
    binPath = configValues.binPath;
    sentryCliCdnUrl = configValues.sentryCliCdnUrl ??
        'https://downloads.sentry-cdn.com/sentry-cli';
    sentryCliVersion = configValues.sentryCliVersion;
    legacyWebSymbolication = configValues.legacyWebSymbolication ?? false;
    ignoreWebSourcePaths = configValues.ignoreWebSourcePaths ?? [];
  }

  /// Null when the release isn't set and can't be derived; see
  /// [releaseProblem].
  String? get effectiveRelease {
    final configRelease = this.release ?? "";
    if (configRelease.isNotEmpty) {
      // Don't mutate release users provide through env or plugin config.
      return configRelease;
    }
    if (releaseProblem != null) return null;
    final app = _detectedApp;
    if (app != null && !_versionConfigured) {
      // Keep the detected version and build number apart, like the SDK, so a
      // '+' in the version name survives a name or dist override.
      var release = name!;
      if (app.version.isNotEmpty) release += '@${app.version}';
      final dist = effectiveDist;
      if (dist != null) release += '+$dist';
      return release;
    }

    var release = name!;

    if (!release.contains('@')) {
      release += '@$version';
    }

    final dist = effectiveDist;
    if ((dist?.isNotEmpty ?? false)) {
      if (!release.contains('+')) {
        release += '+${dist!}';
      } else {
        final values = release.split('+');
        if (values.length == 2) {
          release = '${values.first}+${dist!}';
        }
      }
    }
    return release;
  }

  String? get effectiveDist {
    if (dist?.isNotEmpty ?? false) {
      return dist!;
    }
    final app = _detectedApp;
    if (app != null && !_versionConfigured) return app.dist;

    final version = this.version;
    if (version != null && version.contains('+')) {
      final values = version.split('+');
      return values.last;
    }
    return null;
  }

  /// Why the release can't be derived from name and version, or null.
  String? get releaseProblem {
    if ((release ?? '').isNotEmpty) return null;
    final name = this.name ?? '';
    // Build outputs may leave out the version; the release is then the name.
    final versionOptional = _detectedApp != null && !_versionConfigured;
    final missing = name.trim().isEmpty
        ? 'name'
        : !versionOptional &&
                !name.contains('@') &&
                (version ?? '').trim().isEmpty
            ? 'version'
            : null;
    if (missing == null) return null;
    return 'Cannot derive the release: no $missing is set. Add $missing to '
        'pubspec.yaml or set $missing with --sentry-define=$missing=<value>, '
        'or set the release with SENTRY_RELEASE or '
        '--sentry-define=release=<release>.';
  }

  /// Uses the release and dist of the Android or iOS build outputs under
  /// [buildFilesFolder] instead of the `pubspec.yaml` defaults, so that they
  /// match what sentry_flutter reports. Configured values keep precedence.
  ///
  /// When the outputs can't be read or disagree, keeps the previous defaults
  /// and warns once.
  Future<void> detectRelease() async {
    if ((release?.isNotEmpty ?? false) ||
        (_nameConfigured && _versionConfigured)) {
      return;
    }
    final fs = injector.get<FileSystem>();
    final detection = await detectReleaseFromBuildOutputs(fs, buildFilesFolder);
    if (!detection.found) {
      Log.current.debug('No Android or iOS build outputs in $buildFilesFolder '
          'to read the release from.');
      return;
    }
    final current = effectiveRelease;
    const hint = "set 'release' or SENTRY_RELEASE to the release the app "
        'reports.';
    if (uploadSourceMaps && await fs.directory(webBuildFilesFolder).exists()) {
      // The web SDK reports the pubspec.yaml name, not an application ID.
      Log.current.warn('Found Android or iOS build outputs in '
          '$buildFilesFolder, but web source maps from $webBuildFilesFolder '
          'are uploaded to the same release, so '
          '${current == null ? 'it was not detected' : 'it stays $current'}. '
          'Run the plugin separately for web and mobile builds, or $hint');
      return;
    }
    final app = detection.app;
    if (app == null) {
      Log.current.warn('Release not detected from the Android or iOS build '
          'outputs: ${detection.problem}. '
          '${current == null ? 'To set it' : 'Using $current. To change it'}, '
          '$hint');
      return;
    }
    _applyDetectedRelease(app);
    Log.current.info('Release detected from ${detection.sources.join(', ')}.');
  }

  void _applyDetectedRelease(AppMetadata app) {
    _detectedApp = app;
    if (!_nameConfigured) name = app.name;
    if (!_versionConfigured) version = app.version;
  }

  void _logResolved(ConfigurationLog diagnostics) {
    final env = Platform.environment;
    final detected = _detectedApp == null ? null : 'build outputs';
    final distConfigured = dist?.isNotEmpty ?? false;
    final fallbackSources = <String, String>{
      'name': detected ?? 'pubspec.yaml',
      'version': detected ?? 'pubspec.yaml',
      if (releaseProblem == null)
        'release': detected != null &&
                !_nameConfigured &&
                !_versionConfigured &&
                !distConfigured
            ? detected
            : 'derived from name and version',
      if (effectiveDist != null)
        'dist': _versionConfigured
            ? 'derived from version'
            : detected ?? 'derived from version',
    };
    Object? cliSetting(String key, String? configured, String variable) {
      if (configured != null) return configured;
      if (env[variable] != null) {
        fallbackSources[key] = 'env $variable';
      }
      return env[variable];
    }

    if (release?.isEmpty == true && releaseProblem == null) {
      diagnostics.selected('release', fallbackSources['release']!);
    }
    if (dist?.isEmpty == true) {
      diagnostics.selected('dist', fallbackSources['dist'] ?? 'default');
    }
    diagnostics.show({
      'name': name,
      'version': version,
      'release': effectiveRelease,
      'dist': effectiveDist,
      'org': cliSetting('org', org, 'SENTRY_ORG'),
      'project': cliSetting('project', project, 'SENTRY_PROJECT'),
      'auth_token': cliSetting('auth_token', authToken, 'SENTRY_AUTH_TOKEN'),
      'url': cliSetting('url', url, 'SENTRY_URL'),
      'upload_debug_symbols': uploadDebugSymbols,
      'upload_source_maps': uploadSourceMaps,
      'upload_sources': uploadSources,
      'build_path': buildFilesFolder,
      'web_build_path': _webBuildPath,
      'symbols_path': symbolsFolder,
      'dart_symbol_map_path': dartSymbolMapPath,
      'url_prefix': urlPrefix,
      'wait_for_processing': waitForProcessing,
      'commits': commits,
      'ignore_missing': ignoreMissing,
      'finalize_release': finalizeRelease,
      'log_level': logLevel,
      'bin_dir': binDir,
      'bin_path': binPath,
      'sentry_cli_cdn_url': sentryCliCdnUrl,
      'sentry_cli_version': sentryCliVersion,
      'legacy_web_symbolication': legacyWebSymbolication,
      'ignore_web_source_paths': ignoreWebSourcePaths,
    }, fallbackSources);
  }

  /// Validates the configuration values and log an error if required fields
  /// are missing. Starts no process and downloads nothing.
  bool validateConfigValues() {
    final environments = Platform.environment;

    var successful = true;
    if ((project ?? environments['SENTRY_PROJECT'] ?? '').trim().isEmpty) {
      Log.current.error(
          'Project is empty, check \'project\' at pubspec.yaml or SENTRY_PROJECT env. var.');
      successful = false;
    }
    if ((org ?? environments['SENTRY_ORG'] ?? '').trim().isEmpty) {
      Log.current.error(
          'Organization is empty, check \'org\' at pubspec.yaml or SENTRY_ORG env. var.');
      successful = false;
    }
    if ((authToken ?? environments['SENTRY_AUTH_TOKEN'] ?? '').trim().isEmpty) {
      Log.current.error(
          'Auth Token is empty, check \'auth_token\' at pubspec.yaml or SENTRY_AUTH_TOKEN env. var.');
      successful = false;
    }

    final sentryCliVersion = this.sentryCliVersion;
    if (sentryCliVersion != null && !_isV4OrNewer(sentryCliVersion)) {
      Log.current.error(
          "sentry_cli_version '$sentryCliVersion' is not supported. Set it to 4.0.0 or newer, or remove it to use the bundled Sentry CLI.");
      successful = false;
    }

    final releaseProblem = this.releaseProblem;
    if (releaseProblem != null) {
      Log.current.error(releaseProblem);
      successful = false;
    }

    return successful;
  }

  /// Finds or downloads Sentry CLI and checks that it is v4 or newer.
  Future<bool> prepareCli() async {
    await _findAndSetCliPath();
    try {
      final result =
          injector.get<ProcessManager>().runSync([cliPath!, '--version']);
      final version = '${result.stdout ?? ''}'.trim();
      if (result.exitCode != 0 || !_isV4OrNewer(version)) {
        Log.current.error(
            "'$cliPath' is not Sentry CLI v4 or newer ('--version' printed '$version'). Point bin_path at a v4 'sentry' binary, or remove bin_path to use the bundled Sentry CLI. See https://cli.sentry.dev/getting-started/");
        return false;
      }
    } on Exception catch (exception) {
      Log.current.error(
          'Sentry CLI is not available, please follow https://cli.sentry.dev/getting-started/ \n$exception');
      return false;
    }
    return true;
  }

  /// Sentry CLI v4 prints a bare version, such as `4.0.0`. v3 prints
  /// `sentry-cli 3.8.2`, and self-hosted Sentry's `sentry` command prints
  /// `sentry, version 25.8.0`, so neither matches.
  static bool _isV4OrNewer(String version) {
    final major = RegExp(r'^(\d+)\.\d+\.\d+').firstMatch(version)?.group(1);
    return major != null && int.parse(major) >= 4;
  }

  Future<void> _findAndSetCliPath() async {
    final platform = _getHostPlatform();
    final binPath = this.binPath;
    if (binPath != null && binPath.isNotEmpty) {
      if (platform != null) {
        await injector
            .get<CLISetup>()
            .check(platform, binPath, sentryCliCdnUrl, sentryCliVersion);
      } else {
        Log.current
            .warn('Host platform not supported. Cannot verify Sentry CLI.');
      }
      cliPath = binPath;
      Log.current.debug("Using Sentry CLI at path '$cliPath'");
    } else {
      try {
        cliPath = await _downloadSentryCli(platform);
      } catch (e) {
        Log.current.warn(
            'Failed to download sentry-cli. Trying the installed binary. $e');

        cliPath = _getPreInstalledCli();
        Log.current.debug('Trying to fallback to Sentry CLI at path: $cliPath');
      }
    }
  }

  String _getPreInstalledCli() {
    return Platform.isWindows ? 'sentry.exe' : 'sentry';
  }

  Future<String> _downloadSentryCli(HostPlatform? platform) async {
    if (platform == null) {
      throw Exception(
          'Host platform not supported: ${Platform.operatingSystem} ${SysInfo.kernelArchitecture}');
    }
    final cliPath = await injector
        .get<CLISetup>()
        .download(platform, binDir, sentryCliCdnUrl, sentryCliVersion);
    if (!Platform.isWindows) {
      final result =
          await injector.get<ProcessManager>().run(['chmod', '+x', cliPath]);
      if (result.exitCode != 0) {
        throw Exception(
            'Failed to make binary executable: ${result.stdout}\n${result.stderr}');
      }
    }
    return cliPath;
  }

  HostPlatform? _getHostPlatform() {
    final isArm64 = SysInfo.kernelArchitecture == ProcessorArchitecture.arm64;
    if (Platform.isMacOS) {
      return isArm64 ? HostPlatform.darwinArm64 : HostPlatform.darwinX64;
    } else if (Platform.isWindows) {
      if (SysInfo.kernelBitness == 32) {
        return null;
      }
      return isArm64 ? HostPlatform.windowsArm64 : HostPlatform.windowsX64;
    } else if (Platform.isLinux) {
      switch (SysInfo.kernelArchitecture) {
        case ProcessorArchitecture.arm64:
          return HostPlatform.linuxArm64;
        case ProcessorArchitecture.x86_64:
          return HostPlatform.linuxX64;
      }
    }
    return null;
  }
}
