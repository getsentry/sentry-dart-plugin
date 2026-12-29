import 'dart:convert';
import 'dart:io' show Platform, stdout;

import 'src/cli/debug_id.dart';
import 'src/cli/run.dart';

import 'package:file/file.dart';
import 'package:glob/glob.dart';
import 'package:process/process.dart';

import 'src/cli_arguments.dart';
import 'src/configuration.dart';
import 'src/configuration_values.dart';
import 'src/version.dart';
import 'src/proguard/proguard_mapping.dart';
import 'src/utils/flutter_debug_files.dart';
import 'src/symbol_maps/dart_symbol_map.dart';
import 'src/utils/injector.dart';
import 'src/utils/log.dart';
import 'src/utils/extensions.dart';
import 'src/utils/sentry_cli_args.dart';
import 'src/utils/source_map_warnings.dart';

/// Class responsible to load the configurations and upload the
/// debug symbols and source maps
class SentryDartPlugin {
  late Configuration _configuration;
  final symbolFileRegexp = RegExp(r'[/\\]app[^/\\]+.*\.(dSYM|symbols)$');

  /// SentryDartPlugin ctor. that inits the injectors
  SentryDartPlugin() {
    initInjector();
  }

  /// Method responsible to load the configurations and upload the
  /// debug symbols and source maps
  Future<int> run(List<String> cliArguments) =>
      Log().run(() => _run(cliArguments));

  Future<int> _run(List<String> cliArguments) async {
    var cliFailed = false;
    try {
      // Help, version and argument errors come before any file, network or
      // process access.
      final arguments = CliArguments.parse(cliArguments);
      if (arguments.help) {
        stdout.write(CliArguments.usage);
        return 0;
      }
      if (arguments.version) {
        stdout.writeln('sentry_dart_plugin $pluginVersion');
        return 0;
      }
      final argsConfig = ConfigurationValues.fromDefines(arguments.defines);

      _configuration = injector.get<Configuration>();
      await _configuration.getConfigValues(argsConfig);
      if (!_configuration.validateConfigValues() ||
          !await _configuration.prepareCli()) {
        return 1;
      }

      final release = _configuration.effectiveRelease!;
      final dist = _configuration.effectiveDist;
      final org = _configuration.org ?? Platform.environment['SENTRY_ORG'];
      final project =
          _configuration.project ?? Platform.environment['SENTRY_PROJECT'];
      Log.current.result('Sentry release $release ($org/$project)');

      if (_configuration.uploadDebugSymbols) {
        await _executeCliForDebugSymbols();
      } else if (_configuration.dartSymbolMapPath?.trim().isNotEmpty == true) {
        Log.current.warn(
            'Dart obfuscation map skipped: ${_configuration.dartSymbolMapPath}. '
            'Set upload_debug_symbols to true to upload this map.');
      } else {
        Log.current.info('Debug symbol uploads disabled.');
      }

      if (_configuration.uploadProguard) {
        await _executeCliForProguardMapping();
      } else {
        Log.current.info('ProGuard mapping uploads disabled.');
      }

      await _executeNewRelease(release);

      if (_configuration.uploadSourceMaps) {
        if (_configuration.legacyWebSymbolication) {
          await _executeCliForLegacySourceMaps(release: release, dist: dist);
        } else {
          await _executeCliForSourceMaps(release: release, dist: dist);
        }
      } else {
        Log.current.info('Web source map uploads disabled.');
      }

      if (_configuration.commits.toLowerCase() != 'false') {
        await _executeSetCommits(release);
      } else {
        Log.current.info('Commit association disabled.');
      }

      if (_configuration.finalizeRelease) {
        await _executeFinalizeRelease(release);
        Log.current.result('Release finalized${Log.current.outcome}: $release');
      } else {
        Log.current.result('Release left open${Log.current.outcome}: $release');
      }
    } on ExitError catch (e) {
      cliFailed = e is CliFailure;
      Log.current.flushStartup();
      Log.current.error(e.message);
      return e.code;
    } finally {
      if (cliFailed || Log.current.failedUploads > 0) Log.current.debugHint();
    }
    return 0;
  }

  Future<void> _executeCliForDebugSymbols() async {
    final inputsByOutcome = <CliOutcome, List<String>>{};
    final emptyInputs = <String>[];

    List<String> params = ['debug-files', 'upload'];

    params.addAll(_configuration.logLevelArgs());
    params.addAll(_configuration.orgProjectArgs());

    if (_configuration.uploadSources) {
      params.add('--include-sources');
    } else {
      Log.current.debug('includeSources is disabled, not uploading sources.');
    }

    _addWait(params);

    final fs = injector.get<FileSystem>();
    final debugSymbolPaths =
        enumerateDebugSearchRoots(fs: fs, config: _configuration);
    // [label] names the input in the output; sentry-cli searches [paths].
    Future<void> submit(String label, List<String> paths) async {
      final outcome = await _executeAndLog(
          'Debug symbol upload for $label', [...params, ...paths]);
      if (outcome == CliOutcome.noFiles) {
        emptyInputs.add(label);
      } else {
        inputsByOutcome.putIfAbsent(outcome, () => []).add(label);
      }
    }

    try {
      await for (final root in debugSymbolPaths) {
        final paths = await debugFilesUploadPaths(fs, root);
        if (paths.isNotEmpty) {
          await submit(root, paths);
        }
      }

      for (final path in await _enumerateSymbolFiles()) {
        await submit(path, [path]);
      }
    } on CliFailure {
      for (final entry in inputsByOutcome.entries) {
        for (final path in entry.value) {
          Log.current
              .result('Debug symbols ($path): ${entry.key.description}.');
        }
      }
      rethrow;
    }

    if (inputsByOutcome.isEmpty) {
      final message = emptyInputs.isEmpty
          ? 'Debug symbols skipped: no inputs found in '
              '"${_configuration.symbolsFolder}" or "${_configuration.buildFilesFolder}".'
          : 'Debug symbols skipped: sentry-cli found no debug information '
              'files in ${emptyInputs.length == 1 ? emptyInputs.single : '${emptyInputs.length} input paths'}.';
      const hint =
          'Run the plugin after building. If you use --split-debug-info, '
          'set symbols_path to that directory.';
      if (_configuration.debugSymbolsRequested) {
        Log.current.warn('$message $hint');
      } else if (!_configuration.uploadSourceMaps) {
        Log.current.result('$message $hint');
      } else {
        Log.current.info(message);
      }
    } else {
      for (final entry in inputsByOutcome.entries) {
        final paths = entry.value;
        final inputs =
            paths.length == 1 ? paths.single : '${paths.length} input paths';
        Log.current
            .result('Debug symbols ($inputs): ${entry.key.description}.');
      }
    }
    await _tryUploadDartSymbolMap();
  }

  /// Uploads the Android ProGuard/R8 mappings.
  ///
  /// Each mapping is uploaded under the UUID derived from the R8 map ID in its
  /// header ([proguardUuidFromMapId]). R8 writes the same ID into the app's
  /// DEX, where the SDK reads it at runtime, so nothing has to be embedded
  /// into the app before the build. With [Configuration.proguardUuid] set, a
  /// single mapping is uploaded under that UUID instead.
  Future<void> _executeCliForProguardMapping() async {
    // Like the Dart symbol map, the mapping upload is a side task: an
    // unreadable build output or a failed upload must not stop the release
    // from being created.
    try {
      await _uploadProguardMappings();
    } on Exception catch (e) {
      Log.current.warn('ProGuard mapping skipped: $e');
    }
  }

  Future<void> _uploadProguardMappings() async {
    final fs = injector.get<FileSystem>();
    final mappings = await findProguardMappings(fs: fs, config: _configuration);
    final configuredUuid = _configuration.proguardUuid?.trim() ?? '';

    if (mappings.isEmpty) {
      // Only an Android build is expected to produce a mapping; the same UUID
      // may well be configured for every platform a CI job builds.
      final isAndroidBuild = await fs
          .directory(
              fs.path.join(_configuration.buildFilesFolder, 'app', 'outputs'))
          .exists();
      if (configuredUuid.isNotEmpty && isAndroidBuild) {
        Log.current.warn(
            "'proguard_uuid' is set but no ProGuard mapping file was found. "
            'Is minification enabled for this build?');
      } else {
        Log.current.info('ProGuard mapping skipped: no mapping file found.');
      }
    } else if (configuredUuid.isNotEmpty) {
      await _uploadProguardMappingWithConfiguredUuid(mappings, configuredUuid);
    } else {
      // Each mapping goes up under the UUID of its own R8 map ID, which the
      // SDK derives from the same ID in the app's DEX at runtime.
      final uploadedIds = <String>{};
      for (final mapping in mappings) {
        final String? mapId;
        try {
          mapId = await readProguardMapId(fs, mapping);
        } on Exception catch (e) {
          // Unreadable or not text (FileSystemException, FormatException):
          // skip it, the other variants may still be fine.
          Log.current.warn('ProGuard mapping skipped: $mapping ($e).');
          continue;
        }
        if (mapId == null) {
          Log.current.info(
              "ProGuard mapping '$mapping' has no '# pg_map_id' (not "
              'written by R8?), skipping. Set proguard_uuid to upload it, or '
              'use the Sentry Android Gradle Plugin.');
        } else if (!uploadedIds.contains(mapId) &&
            await _uploadProguardMapping(
                mapping, proguardUuidFromMapId(mapId))) {
          // Only once it's on the server: if the upload failed, another
          // mapping with the same map ID still gets a try.
          uploadedIds.add(mapId);
        }
      }
    }
  }

  /// Uploads one mapping under the configured UUID, which the app must also
  /// report at runtime: the only one found, or `proguard_mapping_path`.
  ///
  /// With several mappings there's no telling which one belongs to the app
  /// that reports this UUID (the newest isn't necessarily the one just built),
  /// and a wrong mapping is worse than none, so nothing is uploaded.
  Future<void> _uploadProguardMappingWithConfiguredUuid(
      List<String> mappings, String uuid) async {
    if (!isValidProguardUuid(uuid)) {
      Log.current.error(
          "'proguard_uuid' is not a valid UUID: '$uuid'. Skipping the ProGuard mapping upload.");
      return;
    }
    if (mappings.length > 1) {
      Log.current.error(
        'Found multiple ProGuard mapping files: ${mappings.join(', ')}. '
        "Can't tell which one belongs to 'proguard_uuid', skipping the "
        "ProGuard mapping upload. Set 'proguard_mapping_path' to the mapping "
        "of this build, or unset 'proguard_uuid' to upload each under its R8 "
        'map ID.',
      );
      return;
    }
    await _uploadProguardMapping(mappings.single, uuid);
  }

  /// Returns whether the upload succeeded.
  Future<bool> _uploadProguardMapping(String mapping, String uuid) async {
    final params = <String>[
      'proguard',
      'upload',
      ..._configuration.logLevelArgs(),
      ..._configuration.orgProjectArgs(),
      '--uuid',
      uuid,
      mapping,
    ];
    try {
      final outcome =
          await _executeAndLog('ProGuard mapping upload for $mapping', params);
      Log.current
          .result('ProGuard mapping ($mapping): ${outcome.description}.');
      return true;
    } on ExitError catch (e) {
      Log.current.failedUploads++;
      Log.current.error(
          '${e.message}\nContinuing release without this ProGuard mapping.');
      return false;
    }
  }

  Future<Set<String>> _enumerateSymbolFiles() async {
    final result = <String>{};
    final fs = injector.get<FileSystem>();

    if (_configuration.symbolsFolder.isNotEmpty) {
      final symbolsRootDir = fs.directory(_configuration.symbolsFolder);
      if (await symbolsRootDir.exists()) {
        await for (final entry in symbolsRootDir.find(symbolFileRegexp)) {
          result.add(entry.path);
        }
      }
    }

    // for backward compatibility, also check the build dir if it has been
    // configured with a different path.
    if (_configuration.buildFilesFolder != _configuration.symbolsFolder) {
      final symbolsRootDir = fs.directory(_configuration.buildFilesFolder);
      if (await symbolsRootDir.exists()) {
        await for (final entry in symbolsRootDir.find(symbolFileRegexp)) {
          result.add(entry.path);
        }
      }
    }
    return result;
  }

  List<String> _releaseCliParams(String subcommand, String release) => [
        'release',
        subcommand,
        release,
        ..._configuration.logLevelArgs(),
        ..._configuration.orgProjectArgs(),
      ];

  /// Upload Dart symbol map(s) if configured.
  /// This is needed to symbolicate Flutter issue titles for obfuscated builds.
  Future<void> _tryUploadDartSymbolMap() async {
    try {
      final fs = injector.get<FileSystem>();
      await uploadDartSymbolMap(fs: fs, config: _configuration);
    } catch (e) {
      Log.current.failedUploads++;
      Log.current
          .error('$e\nContinuing release without this Dart obfuscation map.');
    }
  }

  Future<void> _executeNewRelease(String release) async {
    await _executeAndLog(
        'Create release $release', _releaseCliParams('create', release));
  }

  Future<void> _executeFinalizeRelease(String release) async {
    await _executeAndLog(
        'Finalize release $release', _releaseCliParams('finalize', release));
  }

  Future<void> _executeSetCommits(String release) async {
    final params = _releaseCliParams('set-commits', release);

    if (['auto', 'true', ''].contains(_configuration.commits.toLowerCase())) {
      params.add('--auto');
    } else {
      params.add('--commit');
      params.add(_configuration.commits);
    }

    var noCommits = false;
    await _executeAndLog('Associate commits with $release', params,
        onStdoutLine: (line) {
      if (line.startsWith('No commits found. Leaving release alone.')) {
        noCommits = true;
      }
    });
    Log.current.result(noCommits
        ? 'No new commits to associate.'
        : 'Commit association completed.');
  }

  /// Collect only regular files, applying the same exclusions to the module,
  /// its map and the generated runtime before modifying or staging any files.
  Future<_WebBuild> _collectWebFiles() async {
    final fs = injector.get<FileSystem>();
    final webDir = fs.directory(_configuration.webBuildFilesFolder);
    final build = _WebBuild(_configuration.ignoreWebSourcePaths);
    if (!await webDir.exists()) return build;

    final ignoreGlobs =
        _configuration.ignoreWebSourcePaths.map((p) => Glob(p)).toList();
    const extensions = ['.js', '.js.map', '.wasm', '.wasm.map', '.mjs'];
    await for (final entity
        in webDir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final path = entity.path;
      if (!extensions.any(path.toLowerCase().endsWith)) continue;
      final relative =
          fs.path.relative(path, from: webDir.path).replaceAll(r'\', '/');
      if (ignoreGlobs.any((g) => g.matches(path) || g.matches(relative))) {
        // The CLI checks ignores against the module, then opens its sibling
        // map directly. Excluding a map must also exclude its module.
        if (relative.endsWith('.wasm.map')) {
          build.ignores.add(fs.path.withoutExtension(relative));
        }
        Log.current
            .debug('Ignoring $relative (matched ignore_web_source_paths)');
      } else {
        build.files[path] = entity;
      }
    }
    return build;
  }

  Future<void> _injectDebugIds(
      _WebBuild build, SourceMapWarnings warnings) async {
    final params = [
      'sourcemap',
      'inject',
      _configuration.webBuildFilesFolder,
      ...build.ignoreArgs,
      ..._configuration.logLevelArgs(),
    ];

    await _executeAndLog(
        'Inject debug IDs in ${_configuration.webBuildFilesFolder}', params,
        formatWarning: warnings.duringInjection);

    for (final module in build.wasmModules) {
      if (module.basename != 'main.dart.wasm') continue;
      final loader = build.files[module.parent.childFile('main.dart.mjs').path];
      if (loader != null) await _registerWasmDebugId(module, loader);
    }
  }

  static final _wasmId =
      RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');

  /// Flutter imports this module before invoking the Dart entrypoint. Publishing
  /// the ID here avoids downloading the Wasm binary again at runtime.
  Future<void> _registerWasmDebugId(File module, File loader) async {
    final lookup = await fetchDebugId(
      processManager: injector.get<ProcessManager>(),
      cliPath: _configuration.cliPath!,
      debugFilePath: module.path,
      logLevel: _configuration.cliLogLevel,
    );
    final id = lookup.id;
    if (id == null || !_wasmId.hasMatch(id)) {
      Log.current.warn(
          'Could not register the Wasm debug ID for ${module.path}: '
          '${lookup.reason ?? "invalid build ID"}. Use Sentry CLI 4.9.0 or newer.');
      return;
    }

    final contents = await loader.readAsString();
    final line = 'globalThis._sentryDartWasmDebugId = "$id";';
    final previous = RegExp(
        r'^globalThis\._sentryDartWasmDebugId = "[0-9a-f-]+";$',
        multiLine: true);
    final updated = previous.hasMatch(contents)
        ? contents.replaceFirst(previous, line)
        : '$contents\n$line\n';
    if (updated != contents) await loader.writeAsString(updated);
  }

  Future<void> _uploadSourceMaps(_WebBuild build,
      {required String release,
      required String? dist,
      required SourceMapWarnings warnings}) async {
    List<String> params = [];

    params.add('--release');
    params.add(release);
    if (dist != null) {
      params.add('--dist');
      params.add(dist);
    }
    _addWait(params);
    _addUrlPrefix(params);

    final prefixesToStrip = await _extractPrefixesToStrip(build.jsMaps);

    if (prefixesToStrip.isEmpty) {
      Log.current.debug('No prefixes to strip found in source maps.');
    }

    for (final prefix in prefixesToStrip) {
      params.add('--strip-prefix');
      params.add(prefix);
    }

    params.addAll(build.ignoreArgs);
    params.addAll(_configuration.logLevelArgs());
    params.addAll(_configuration.orgProjectArgs());

    await _uploadWebFiles(build, params, warnings);
  }

  /// Runs `sentry sourcemap upload` on the web build folder with [params].
  ///
  /// For source context we embed Dart sources in temporary copies of JS maps.
  /// The CLI uploads Wasm modules and their maps separately from JS bundles.
  Future<void> _uploadWebFiles(
      _WebBuild build, List<String> params, SourceMapWarnings warnings) async {
    if (!_configuration.uploadSources) {
      await _runWebUpload([
        'sourcemap',
        'upload',
        _configuration.webBuildFilesFolder,
        ...params,
        // --no-rewrite still uploads Wasm modules with an existing build ID.
        if (_configuration.legacyWebSymbolication) ...['--ignore', '*.wasm'],
      ], warnings);
      return;
    }

    final stagingDir = await _stageWebFilesWithDartSources(build);
    try {
      await _runWebUpload(
          ['sourcemap', 'upload', stagingDir.path, ...params], warnings);
    } finally {
      await stagingDir.delete(recursive: true);
    }
  }

  static final _parentDirPattern = RegExp(r'^(?:\.\./)+');

  /// Copies JS files, Wasm modules and source maps from the web build to a
  /// temporary folder, and embeds each Dart source under the project root
  /// that a map references into that map's `sourcesContent`.
  Future<Directory> _stageWebFilesWithDartSources(_WebBuild build) async {
    final fs = injector.get<FileSystem>();
    final webDir = fs.directory(_configuration.webBuildFilesFolder).absolute;
    final projectRoot = fs.currentDirectory.absolute.path;
    final stagingDir =
        await fs.systemTempDirectory.createTemp('sentry_dart_plugin_web');

    Future<File> stagedCopyOf(File file) async {
      final relative = fs.path.relative(file.absolute.path, from: webDir.path);
      final target = stagingDir.childFile(relative);
      await target.parent.create(recursive: true);
      return target;
    }

    for (final file in build.jsFiles) {
      await file.copy((await stagedCopyOf(file)).path);
    }
    if (!_configuration.legacyWebSymbolication) {
      for (final module in build.wasmModules) {
        final map = build.files['${module.path}.map']!;
        await module.copy((await stagedCopyOf(module)).path);
        await map.copy((await stagedCopyOf(map)).path);
      }
    }

    var embedded = 0;
    for (final mapFile in build.jsMaps) {
      final content = await mapFile.readAsString();
      final staged = await stagedCopyOf(mapFile);
      Object? sourceMap;
      try {
        sourceMap = jsonDecode(content);
      } on FormatException {
        // Upload it as it is; the CLI reports invalid maps.
      }
      final sources =
          sourceMap is Map<String, dynamic> ? sourceMap['sources'] : null;
      if (sourceMap is! Map<String, dynamic> || sources is! List) {
        await staged.writeAsString(content);
        continue;
      }

      final existing = sourceMap['sourcesContent'];
      final sourcesContent = List<Object?>.generate(
        sources.length,
        (i) => existing is List && i < existing.length ? existing[i] : null,
      );
      for (var i = 0; i < sources.length; i++) {
        final source = sources[i];
        if (sourcesContent[i] != null ||
            source is! String ||
            !source.endsWith('.dart') ||
            (Uri.tryParse(source)?.hasScheme ?? true)) {
          continue;
        }
        // dart2js writes the paths relative to its output folder in
        // .dart_tool, so they resolve against the project root once the
        // leading `../` segments are stripped, as the uploaded maps are.
        final path = fs.path.normalize(fs.path.join(
          projectRoot,
          source.replaceFirst(_parentDirPattern, ''),
        ));
        final dartFile = fs.file(path);
        if (fs.path.isWithin(projectRoot, path) && await dartFile.exists()) {
          sourcesContent[i] = await dartFile.readAsString();
          embedded++;
        }
      }
      sourceMap['sourcesContent'] = sourcesContent;
      await staged.writeAsString(jsonEncode(sourceMap));
    }
    Log.current
        .debug('Embedded $embedded Dart source file(s) into the source maps.');

    return stagingDir;
  }

  String get _webUrlPrefix {
    final prefix = _configuration.urlPrefix;
    return prefix != null && prefix.startsWith('~') ? prefix : '~';
  }

  /// Extracts and returns a list of path prefixes to strip from source maps.
  ///
  /// The prefixes are sorted from most specific to least specific to ensure
  /// correct stripping behavior. This includes:
  /// - Paths leading up to Flutter source references
  /// - General relative path prefixes like '../', '../../', etc.
  Future<List<String>> _extractPrefixesToStrip(
      Iterable<File> sourceMapFiles) async {
    final Set<String> flutterPrefixes = {};
    final Set<String> parentDirPrefixes = {};
    const flutterFragment = '/flutter/packages/flutter/lib/src/';

    for (final sourceMapFile in sourceMapFiles) {
      late final Map<String, dynamic> sourceMap;
      try {
        final content = await sourceMapFile.readAsString();
        sourceMap = jsonDecode(content) as Map<String, dynamic>;
      } catch (e) {
        Log.current.warn(
            'Prefix Extraction: could not decode source map file ${sourceMapFile.path}');
        continue;
      }

      final sources = sourceMap['sources'];
      if (sources is! List) {
        Log.current.debug(
            'Prefix Extraction: no sources found in source map file ${sourceMapFile.path}');
        continue;
      }

      for (final entry in sources.whereType<String>()) {
        final index = entry.indexOf(flutterFragment);
        if (index > 0) {
          flutterPrefixes.add(entry.substring(0, index));
        }
      }

      for (final entry in sources.whereType<String>()) {
        final match = _parentDirPattern.firstMatch(entry);
        if (match != null) {
          final prefix = match.group(0)!;
          // Each ../ segment is 3 characters long.
          final matchCount = prefix.length ~/ 3;
          parentDirPrefixes.add('../' * matchCount);
        }
      }
    }

    final sortedParentDirPrefixes = parentDirPrefixes.toList()
      ..sort((a, b) => b.split('../').length.compareTo(a.split('../').length));

    return [
      ...flutterPrefixes,
      ...sortedParentDirPrefixes,
    ];
  }

  Future<void> _executeCliForLegacySourceMaps(
      {required String release, required String? dist}) async {
    // Legacy symbolication matches files by release and URL instead of debug
    // ids, so `--no-rewrite` keeps the CLI from injecting debug ids.
    final params = <String>['--release', release, '--no-rewrite'];

    final configDist = _configuration.dist ?? "";
    if (configDist.isNotEmpty) {
      // Don't mutate dist users provide through env or plugin config.
      params.add('--dist');
      params.add(configDist);
    } else if (release.contains('+')) {
      params.add('--dist');
      final values = release.split('+');
      params.add(values.last);
    }

    _addWait(params);
    _addUrlPrefix(params);
    params.addAll(_configuration.logLevelArgs());
    params.addAll(_configuration.orgProjectArgs());

    final warnings = SourceMapWarnings(injector.get<FileSystem>(),
        [_configuration.webBuildFilesFolder], _webUrlPrefix);
    await _uploadWebFiles(await _collectWebFiles(), params, warnings);
  }

  Future<void> _executeCliForSourceMaps(
      {required String release, required String? dist}) async {
    final warnings = SourceMapWarnings(injector.get<FileSystem>(),
        [_configuration.webBuildFilesFolder], _webUrlPrefix);
    final build = await _collectWebFiles();
    if (build.jsFiles.isNotEmpty || build.wasmModules.isNotEmpty) {
      await _injectDebugIds(build, warnings);
      await _uploadSourceMaps(build,
          release: release, dist: dist, warnings: warnings);
    } else {
      final directory = _configuration.webBuildFilesFolder;
      final exists =
          await injector.get<FileSystem>().directory(directory).exists();
      final reason = exists
          ? 'no matching JavaScript files or Wasm source maps'
          : 'directory does not exist';
      final hint = exists
          ? 'Check the build output and ignore_web_source_paths.'
          : 'Build the web app first, or check build_path and web_build_path.';
      Log.current.warn('Web source maps skipped: $directory ($reason). $hint');
    }
  }

  Future<void> _runWebUpload(
      List<String> params, SourceMapWarnings warnings) async {
    final path = _configuration.webBuildFilesFolder;
    var inReport = false;
    var sawScripts = false;
    var sawMaps = false;
    final outcome = await _executeAndLog(
        'Upload web source maps from $path', params,
        formatWarning: warnings.duringUpload, onStdoutLine: (line) {
      if (line == 'Source Map Upload Report') inReport = true;
      if (!inReport) return;
      if (line == '  Scripts') sawScripts = true;
      if (line == '  Source Maps' ||
          (line.startsWith('    ') && line.contains(' (embedded sourcemap'))) {
        sawMaps = true;
      }
    });
    if (outcome == CliOutcome.noFiles) {
      Log.current
          .warn('Web source maps skipped: sentry-cli found no files in $path.');
    } else if (sawScripts && !sawMaps) {
      final message =
          'Web scripts ($path): ${outcome.description}. No source maps in the upload. '
          'For Flutter, rebuild with flutter build web --source-maps.';
      if (warnings.reportedMissingReference) {
        Log.current.result(message);
      } else {
        Log.current.warn(message);
      }
    } else {
      Log.current.result('Web source maps ($path): ${outcome.description}.');
    }
  }

  void _addUrlPrefix(List<String> releaseDartFilesParams) {
    if (_configuration.urlPrefix != null) {
      if (!_configuration.urlPrefix!.startsWith("~")) {
        Log.current.warn('Ignoring url_prefix: the value must start with ~.');
        return;
      }
      releaseDartFilesParams.add('--url-prefix');
      releaseDartFilesParams.add(_configuration.urlPrefix!);
    }
  }

  Future<CliOutcome> _executeAndLog(String operation, List<String> params,
          {Future<String?> Function(String)? formatWarning,
          void Function(String)? onStdoutLine}) =>
      runCli(
          injector.get<ProcessManager>(), [_configuration.cliPath!, ...params],
          operation: operation,
          environment: _configuration.cliEnvironment(),
          onStdoutLine: onStdoutLine,
          formatWarning: formatWarning);

  /// Sentry CLI v4 waits for processing by default in CI, so not waiting
  /// needs `--no-wait`.
  void _addWait(List<String> params) {
    params.add(_configuration.waitForProcessing ? '--wait' : '--no-wait');
  }
}

/// A single snapshot of the paths used for injection, staging and upload.
class _WebBuild {
  _WebBuild(List<String> patterns) : ignores = {...patterns};

  final files = <String, File>{};
  final Set<String> ignores;

  Iterable<File> get jsFiles =>
      files.values.where((f) => f.path.toLowerCase().endsWith('.js'));
  Iterable<File> get jsMaps =>
      files.values.where((f) => f.path.toLowerCase().endsWith('.js.map'));

  // Flutter ships standalone renderer modules that have no source maps.
  Iterable<File> get wasmModules => files.values.where((file) =>
      file.path.endsWith('.wasm') && files.containsKey('${file.path}.map'));

  List<String> get ignoreArgs => [
        for (final pattern in ignores) ...['--ignore', pattern],
      ];
}
