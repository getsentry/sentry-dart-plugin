import 'dart:async';
import 'dart:io';

import 'package:file/file.dart';
import 'package:process/process.dart';
import 'package:system_info2/system_info2.dart';

import 'cli/host_platform.dart';
import 'cli/setup.dart';
import 'configuration_values.dart';
import 'utils/config-reader/config_reader.dart';
import 'utils/extensions.dart';
import 'utils/injector.dart';
import 'utils/log.dart';

class Configuration {
  static const String defaultSymbolsFolder = '.';

  late final FileSystem _fs = injector.get<FileSystem>();

  /// The Build folder, defaults `build`.
  late String buildFilesFolder;

  /// Whether to upload debug symbols, defaults to true
  late bool uploadDebugSymbols;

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

  // The log level (trace, debug, info, warn, error), defaults to warn, or set env. var. SENTRY_LOG_LEVEL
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
  late String version;

  /// The Apps name, defaults to [name] from pubspec
  late String name;

  /// the Web Build folder, defaults to `web`.
  /// Relative to the [buildFilesFolder] so the default resolves to `build/web`.
  late String webBuildFilesFolder;

  /// The directory passed to `--split-debug-info`, defaults to '.'
  late String symbolsFolder;

  /// Explicit path to the Dart obfuscation map file. Optional.
  late String? dartSymbolMapPath;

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

  /// Loads the configuration values
  Future<void> getConfigValues(List<String> cliArguments) async {
    const taskName = 'reading config values';
    Log.startingTask(taskName);

    loadConfig(
      argsConfig: ConfigurationValues.fromArguments(cliArguments),
      fileConfig: ConfigurationValues.fromReader(ConfigReader()),
      platformEnvConfig: ConfigurationValues.fromPlatformEnvironment(
        Platform.environment,
      ),
    );

    await _findAndSetCliPath();

    Log.taskCompleted(taskName);
  }

  void loadConfig({
    required ConfigurationValues argsConfig,
    required ConfigurationValues fileConfig,
    required ConfigurationValues platformEnvConfig,
  }) {
    final pubspec = ConfigReader.getPubspec();

    final configValues = ConfigurationValues.merged(
      args: argsConfig,
      file: fileConfig,
      platformEnv: platformEnvConfig,
    );

    release = configValues.release;
    dist = configValues.dist;
    version = configValues.version ?? pubspec['version'].toString();
    name = configValues.name ?? pubspec['name'].toString();
    uploadDebugSymbols = configValues.uploadDebugSymbols ?? true;
    uploadSourceMaps = configValues.uploadSourceMaps ?? false;
    uploadSources = configValues.uploadSources ?? false;
    commits = configValues.commits ?? 'auto';
    ignoreMissing = configValues.ignoreMissing ?? false;
    finalizeRelease = configValues.finalizeRelease ?? true;

    buildFilesFolder = configValues.buildPath ?? 'build';
    // uploading JS and Map files need to have the correct folder structure
    // otherwise symbolication fails, the default path for the web build folder is web
    // but can be customized so making it flexible.
    final webBuildPath = configValues.webBuildPath ?? 'web';
    webBuildFilesFolder = _fs.path.join(buildFilesFolder, webBuildPath);
    final symbolsPath = configValues.symbolsPath;
    symbolsFolder = symbolsPath == null || symbolsPath.isEmpty
        ? defaultSymbolsFolder
        : symbolsPath;
    dartSymbolMapPath = configValues.dartSymbolMapPath;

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

  /// Validates the configuration values and log an error if required fields
  /// are missing
  bool validateConfigValues() {
    const taskName = 'validating config values';
    Log.startingTask(taskName);

    final environments = Platform.environment;

    var successful = true;
    if (project.isNull && environments['SENTRY_PROJECT'].isNull) {
      Log.error(
          'Project is empty, check \'project\' at pubspec.yaml or SENTRY_PROJECT env. var.');
      successful = false;
    }
    if (org.isNull && environments['SENTRY_ORG'].isNull) {
      Log.error(
          'Organization is empty, check \'org\' at pubspec.yaml or SENTRY_ORG env. var.');
      successful = false;
    }
    if (authToken.isNull && environments['SENTRY_AUTH_TOKEN'].isNull) {
      Log.error(
          'Auth Token is empty, check \'auth_token\' at pubspec.yaml or SENTRY_AUTH_TOKEN env. var.');
      successful = false;
    }

    final sentryCliVersion = this.sentryCliVersion;
    if (sentryCliVersion != null && !_isV4OrNewer(sentryCliVersion)) {
      Log.error(
          "sentry_cli_version '$sentryCliVersion' is not supported. Set it to 4.0.0 or newer, or remove it to use the bundled Sentry CLI.");
      successful = false;
    }

    try {
      final result =
          injector.get<ProcessManager>().runSync([cliPath!, '--version']);
      final version = '${result.stdout ?? ''}'.trim();
      if (result.exitCode != 0 || !_isV4OrNewer(version)) {
        Log.error(
            "'$cliPath' is not Sentry CLI v4 or newer ('--version' printed '$version'). Point bin_path at a v4 'sentry' binary, or remove bin_path to use the bundled Sentry CLI. See https://cli.sentry.dev/getting-started/");
        successful = false;
      }
    } on Exception catch (exception) {
      Log.error(
          'Sentry CLI is not available, please follow https://cli.sentry.dev/getting-started/ \n$exception');
      successful = false;
    }

    if (successful) {
      Log.taskCompleted(taskName);
    }
    return successful;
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
        Log.warn('Host platform not supported. Cannot verify Sentry CLI.');
      }
      cliPath = binPath;
      Log.info("Using Sentry CLI at path '$cliPath'");
    } else {
      try {
        cliPath = await _downloadSentryCli(platform);
      } catch (e) {
        Log.error("Failed to download Sentry CLI: $e");

        cliPath = _getPreInstalledCli();
        Log.info('Trying to fallback to Sentry CLI at path: $cliPath');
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
