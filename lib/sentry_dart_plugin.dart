import 'dart:convert';
import 'dart:io' show Platform;

import 'src/cli/run.dart';

import 'package:file/file.dart';
import 'package:glob/glob.dart';
import 'package:process/process.dart';

import 'src/configuration.dart';
import 'src/proguard/jvm_sources.dart';
import 'src/proguard/proguard_mapping.dart';
import 'src/utils/flutter_debug_files.dart';
import 'src/symbol_maps/dart_symbol_map.dart';
import 'src/utils/injector.dart';
import 'src/utils/log.dart';
import 'src/utils/sentry_cli_args.dart';
import 'src/utils/extensions.dart';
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
    _configuration = injector.get<Configuration>();

    var cliFailed = false;
    try {
      await _configuration.getConfigValues(cliArguments);
      if (!_configuration.validateConfigValues()) {
        return 1;
      }

      final release = _configuration.effectiveRelease;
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

      if (_configuration.uploadSources) {
        await _executeCliForJvmSources();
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

    List<String> params = [];

    params.addAll(_configuration.baseArgs());

    params.add('debug-files');
    params.add('upload');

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
    final params = <String>[];
    params.addAll(_configuration.baseArgs());
    params.add('upload-proguard');
    params.addAll(_configuration.orgProjectArgs());
    params.addAll(['--uuid', uuid, mapping]);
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

  /// Uploads the Java/Kotlin sources of the Android app as a source bundle
  /// for the R8 map ID of each mapping, under [jvmSourceBundleIdFromMapId].
  /// The SDK derives the same ID from the map ID in the app's DEX and reports
  /// it as a `jvm` debug image, so nothing is embedded into the app.
  Future<void> _executeCliForJvmSources() async {
    // A side task like the mapping upload: never stops the release.
    try {
      await _uploadJvmSources();
    } on Exception catch (e) {
      Log.current.warn('JVM sources skipped: $e');
    }
  }

  Future<void> _uploadJvmSources() async {
    final fs = injector.get<FileSystem>();
    if ((_configuration.proguardUuid?.trim() ?? '').isNotEmpty) {
      // The SDK only derives IDs from the R8 map ID when no ProGuard UUID is
      // set, so a bundle under a derived ID would never be reported.
      Log.current.info("JVM sources skipped: 'proguard_uuid' is set.");
      return;
    }

    final mappings = await findProguardMappings(fs: fs, config: _configuration);
    if (mappings.isEmpty) {
      Log.current.info('JVM sources skipped: no R8 mapping found. Is '
          'minification enabled for this build?');
      return;
    }
    // The build outputs can't tell which variant this run built: a build
    // with every Gradle task UP-TO-DATE rewrites none of them. So each
    // mapping gets the sources on disk if they haven't changed since its
    // variant was built, the variant built last first.
    final dated = await dateMappings(fs, _configuration, mappings);
    final mapIds = <DatedMapping, String>{};
    for (final mapping in dated) {
      try {
        final mapId = await readProguardMapId(fs, mapping.path);
        if (mapId == null) {
          Log.current
              .info('JVM sources (${mapping.path}) skipped: no R8 map ID.');
        } else {
          mapIds[mapping] = mapId;
        }
      } on Exception catch (e) {
        Log.current.warn('JVM sources (${mapping.path}) skipped: $e');
      }
    }
    final bundled = <String>{};
    for (final entry in mapIds.entries) {
      final mapping = entry.key;
      final variantsWithSameId = [
        for (final other in mapIds.entries)
          if (other.key != mapping && other.value == entry.value)
            variantOfMapping(fs, _configuration, other.key.path),
      ].whereType<String>().toList();
      try {
        await _uploadJvmSourcesFor(
            fs, mapping, entry.value, variantsWithSameId, bundled,
            builtLast: mapping == dated.first);
      } on Exception catch (e) {
        Log.current.warn('JVM sources (${mapping.path}) skipped: $e');
      }
    }
  }

  /// Uploads the sources of the variant of [mapping], unless its [mapId] is
  /// in [bundled] already, and adds it there once uploaded. Files that differ
  /// in one of [variantsWithSameId] are left out. [builtLast]:
  /// whether its variant was built last, so most likely by this run, which
  /// warns rather than informs of a skip.
  Future<void> _uploadJvmSourcesFor(FileSystem fs, DatedMapping mapping,
      String mapId, List<String> variantsWithSameId, Set<String> bundled,
      {required bool builtLast}) async {
    final path = mapping.path;
    if (bundled.contains(mapId)) {
      Log.current.debug('JVM sources ($path) skipped: map ID $mapId is '
          'bundled already.');
      return;
    }
    final variant = variantOfMapping(fs, _configuration, path);

    final sagpMeta =
        await findSagpDebugMeta(fs, _configuration, variant: variant);
    if (sagpMeta != null && !sagpMeta.bundlesSources) {
      // The SDK reports the ProGuard UUID and never derives an ID from the
      // R8 map ID, so a bundle under such an ID would never be used.
      Log.current.warn('JVM sources ($path) skipped: the app reports the '
          'ProGuard UUID of the Sentry Android Gradle Plugin '
          '(${sagpMeta.path}). Turn on its source context '
          '(includeSourceContext) to upload the sources.');
      return;
    }
    if (sagpMeta != null) {
      final message = 'JVM sources ($path) skipped: the Sentry Android '
          'Gradle Plugin already bundles them (${sagpMeta.path}). If it no '
          "longer does, run 'flutter clean' and build again.";
      if (variant != null) {
        // AGP rewrites the merged assets of this variant on every build of
        // it, so the file is this build's: the normal case with SAGP.
        Log.current.info(message);
      } else {
        // Any variant's file counts, maybe one left over from an earlier
        // build: warn, so that it doesn't silently turn this upload off.
        Log.current.warn(message);
      }
      return;
    }

    final roots = await findJvmSourceRoots(
        fs: fs, config: _configuration, variant: variant);
    if (roots.isEmpty) {
      Log.current.info('JVM sources ($path) skipped: no Java/Kotlin source '
          "folder found. Set 'jvm_source_paths' to the folders to upload.");
      return;
    }

    // A bundle of sources changed since the build would show code the
    // release never ran, and could replace its correct bundle.
    final changed = await findSourceChangedSince(fs, roots, mapping.builtAt);
    if (changed != null) {
      final message = 'JVM sources ($path) skipped: $changed changed after '
          'this Android build (${mapping.builtAt}). Build the app again to '
          'upload them.';
      if (builtLast) {
        Log.current.warn(message);
      } else {
        Log.current.info(message);
      }
      return;
    }

    final differing = variant == null
        ? const <String>{}
        : await findSourcesDifferingIn(
            fs: fs,
            config: _configuration,
            variant: variant,
            others: variantsWithSameId);
    if (differing.isNotEmpty) {
      Log.current.info('JVM sources ($path): leaving out '
          '${differing.join(', ')}, which differ in '
          '${variantsWithSameId.join(', ')} with the same R8 map ID.');
    }

    final tempDir =
        await fs.systemTempDirectory.createTemp('sentry_jvm_sources');
    try {
      final staged = fs.directory(fs.path.join(tempDir.path, 'sources'));
      await staged.create();
      final fileCount =
          await stageJvmSources(fs, roots, staged, exclude: differing);
      if (fileCount == 0) {
        Log.current.info(
            'JVM sources ($path) skipped: no files in ${roots.join(', ')}.');
        return;
      }
      Log.current.debug(
          'JVM sources ($path): $fileCount files from ${roots.join(', ')}.');

      final bundles = fs.directory(fs.path.join(tempDir.path, 'bundles'));
      await bundles.create();
      final bundleId = jvmSourceBundleIdFromMapId(mapId);
      await _executeAndLog('JVM source bundle $bundleId', [
        ..._configuration.baseArgs(),
        'debug-files',
        'bundle-jvm',
        ..._configuration.orgProjectArgs(),
        '--output',
        bundles.path,
        '--debug-id',
        bundleId,
        staged.path,
      ]);

      final params = [
        ..._configuration.baseArgs(),
        'debug-files',
        'upload',
        ..._configuration.orgProjectArgs(),
        '--type',
        'jvm',
      ];
      _addWait(params);
      params.add(bundles.path);
      final outcome = await _executeAndLog('JVM source bundle upload', params);
      // Only now: a skipped or failed variant leaves the ID to the next one.
      bundled.add(mapId);
      Log.current.result('JVM sources ($path): ${outcome.description}.');
    } on ExitError catch (e) {
      Log.current.failedUploads++;
      Log.current
          .error('${e.message}\nContinuing release without JVM sources.');
    } finally {
      await tempDir.delete(recursive: true);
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
    await _executeAndLog('Create release $release',
        [..._configuration.releasesArgs(), 'new', release]);
  }

  Future<void> _executeFinalizeRelease(String release) async {
    await _executeAndLog('Finalize release $release',
        [..._configuration.releasesArgs(), 'finalize', release]);
  }

  Future<void> _executeSetCommits(String release) async {
    final params = [
      ..._configuration.releasesArgs(),
      'set-commits',
      release,
    ];

    if (['auto', 'true', ''].contains(_configuration.commits.toLowerCase())) {
      params.add('--auto');
    } else {
      params.add('--commit');
      params.add(_configuration.commits);
    }

    if (_configuration.ignoreMissing) {
      params.add('--ignore-missing');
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

  /// Returns every file inside [_configuration.webBuildFilesFolder] whose
  /// path ends with [extension] **and** is *not* matched by an ignore glob.
  ///
  /// The generic type `T` lets the caller decide what they want back
  /// (e.g. `String` path vs. `File` object).
  Future<List<T>> _collectWebFiles<T>({
    required String extension,
    required T Function(File) builder,
  }) async {
    final fs = injector.get<FileSystem>();
    final webDir = fs.directory(_configuration.webBuildFilesFolder);

    // Fast-fail if the directory doesn’t exist.
    if (!await webDir.exists()) {
      return <T>[];
    }

    // Compile ignore globs once instead of on every iteration.
    final ignoreGlobs =
        _configuration.ignoreWebSourcePaths.map((p) => Glob(p)).toList();

    bool shouldIgnore(String absolute, String relative) =>
        ignoreGlobs.any((g) => g.matches(absolute) || g.matches(relative));

    final results = <T>[];

    await for (final entity
        in webDir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;

      final path = entity.path;
      if (!path.toLowerCase().endsWith(extension)) continue;

      final relative = fs.path
          .relative(path, from: _configuration.webBuildFilesFolder)
          .replaceAll(r'\', '/');

      if (!shouldIgnore(path, relative)) {
        results.add(builder(entity));
      } else {
        Log.current
            .debug('Ignoring $relative (matched ignore_web_source_paths)');
      }
    }

    return results;
  }

  Future<List<String>> _findAllJsFilePaths() => _collectWebFiles<String>(
        extension: '.js',
        builder: (file) => file.path,
      );

  Future<List<File>> _findAllSourceMapFiles() => _collectWebFiles<File>(
        extension: '.js.map',
        builder: (file) => file.absolute,
      );

  Future<bool> _injectDebugIds(SourceMapWarnings warnings) async {
    List<String> params = [];
    if (_configuration.logLevel != null) {
      params.addAll(['--log-level', _configuration.logLevel!]);
    }
    params.add('sourcemaps');

    // There is currently a sentry-cli bug that mutates the Flutter Web source map
    // in such a way that it becomes corrupt / invalid -> that's why we need to
    // inject each file separately instead of using a directory
    // TODO(buenaflor): in the future we should use the directory when sentry-cli is fixed
    final jsFilePaths = await _findAllJsFilePaths();
    if (jsFilePaths.isEmpty) {
      return false;
    }

    params.add('inject');
    for (final path in jsFilePaths) {
      params.add(path);
    }

    params.addAll(_configuration.orgProjectArgs());

    await _executeAndLog(
        'Inject debug IDs in ${_configuration.webBuildFilesFolder}', params,
        formatWarning: warnings.duringInjection);
    return true;
  }

  Future<void> _uploadSourceMaps(
      {required String release,
      required String? dist,
      required SourceMapWarnings warnings}) async {
    List<String> params = [];

    params.addAll(_configuration.baseArgs());
    params.add('sourcemaps');
    params.add('upload');
    params.add('--release');
    params.add(release);
    if (dist != null) {
      params.add('--dist');
      params.add(dist);
    }
    _addWait(params);
    _addUrlPrefix(params);
    params.add(_configuration.webBuildFilesFolder);
    params.add('--ext');
    params.add('js');
    params.add('--ext');
    params.add('map');

    final sourceMapFiles = await _findAllSourceMapFiles();
    final prefixesToStrip = await _extractPrefixesToStrip(sourceMapFiles);

    if (prefixesToStrip.isEmpty) {
      Log.current.debug('No prefixes to strip found in source maps.');
    }

    for (final prefix in prefixesToStrip) {
      params.add('--strip-prefix');
      params.add(prefix);
    }

    if (_configuration.uploadSources) {
      // In the sourcemap dart source files are prefixed with /lib - we'd have to
      // add the --url-prefix ~/lib however this would be applied to all files - even the source map -
      // and not only the dart source files meaning symbolication would not work correctly
      // TODO(buenaflor): revisit this approach when we can add --url-prefixes to specific files
      params.add('./');
      params.add('--ext');
      params.add('dart');
    }

    for (final ignorePattern in _configuration.ignoreWebSourcePaths) {
      params.add('--ignore');
      params.add(ignorePattern);
    }

    params.addAll(_configuration.orgProjectArgs());

    await _runWebUpload(params, warnings);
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
      List<File> sourceMapFiles) async {
    final Set<String> flutterPrefixes = {};
    final Set<String> parentDirPrefixes = {};
    final parentDirPattern = RegExp(r'^(?:\.\./)+');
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
        final match = parentDirPattern.firstMatch(entry);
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
    // `releases files <release> upload-sourcemaps` was removed in sentry-cli 3.
    // `sourcemaps upload --release <release>` uploads the same release-bound
    // artifacts; we simply don't inject debug ids in legacy mode.
    void addExtensionToParams(List<String> exts, List<String> params,
        String release, String folder, String? urlPrefix) {
      params.add('sourcemaps');
      params.add('upload');
      params.add('--release');
      params.add(release);
      params.add(folder);

      for (final ext in exts) {
        params.add('--ext');
        params.add(ext);
      }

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

      if (urlPrefix != null) {
        params.add("--url-prefix");
        params.add(urlPrefix);
      }

      params.addAll(_configuration.orgProjectArgs());
    }

    final params = <String>[];
    params.addAll(_configuration.baseArgs());

    // upload source maps (js and map)
    List<String> releaseJsFilesParams = [];
    releaseJsFilesParams.addAll(params);

    addExtensionToParams(
      ['map', 'js'],
      releaseJsFilesParams,
      release,
      _configuration.webBuildFilesFolder,
      null,
    );

    _addWait(releaseJsFilesParams);
    _addUrlPrefix(releaseJsFilesParams);

    final fs = injector.get<FileSystem>();
    final warnings = SourceMapWarnings(
        fs, [_configuration.webBuildFilesFolder], _webUrlPrefix);
    await _runWebUpload(releaseJsFilesParams, warnings);

    if (_configuration.uploadSources) {
      // upload source files (dart)
      List<String> releaseDartFilesParams = [];
      releaseDartFilesParams.addAll(params);

      addExtensionToParams(
        ['dart'],
        releaseDartFilesParams,
        release,
        'lib',
        '~/lib/',
      );

      _addWait(releaseDartFilesParams);

      final sourceOutcome = await _executeAndLog(
          'Upload Dart sources from lib', releaseDartFilesParams,
          formatWarning: SourceMapWarnings(fs, ['lib'], '~/lib/').duringUpload);
      if (sourceOutcome == CliOutcome.noFiles) {
        Log.current
            .warn('Dart sources skipped: sentry-cli found no files in lib.');
      } else {
        Log.current.result('Dart sources (lib): ${sourceOutcome.description}.');
      }
    }
  }

  Future<void> _executeCliForSourceMaps(
      {required String release, required String? dist}) async {
    final warnings = SourceMapWarnings(
        injector.get<FileSystem>(),
        [
          _configuration.webBuildFilesFolder,
          if (_configuration.uploadSources) '.',
        ],
        _webUrlPrefix);
    final debugIdInjectionSucceeded = await _injectDebugIds(warnings);
    if (debugIdInjectionSucceeded) {
      await _uploadSourceMaps(release: release, dist: dist, warnings: warnings);
    } else {
      final directory = _configuration.webBuildFilesFolder;
      final exists =
          await injector.get<FileSystem>().directory(directory).exists();
      final reason =
          exists ? 'no matching JavaScript files' : 'directory does not exist';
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
          onStdoutLine: onStdoutLine,
          formatWarning: formatWarning);

  void _addWait(List<String> params) {
    if (_configuration.waitForProcessing) {
      params.add('--wait');
    }
  }
}
