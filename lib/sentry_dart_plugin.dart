import 'dart:convert';

import 'package:file/file.dart';
import 'package:glob/glob.dart';
import 'package:process/process.dart';

import 'src/configuration.dart';
import 'src/utils/flutter_debug_files.dart';
import 'src/symbol_maps/dart_symbol_map.dart';
import 'src/utils/injector.dart';
import 'src/utils/log.dart';
import 'src/utils/extensions.dart';
import 'src/utils/sentry_cli_args.dart';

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
  Future<int> run(List<String> cliArguments) async {
    _configuration = injector.get<Configuration>();

    try {
      await _configuration.getConfigValues(cliArguments);
      if (!_configuration.validateConfigValues()) {
        return 1;
      }

      if (_configuration.uploadDebugSymbols) {
        await _executeCliForDebugSymbols();
      } else {
        Log.info('uploadNativeSymbols is disabled.');
      }

      final release = _release;
      final dist = _dist;

      await _executeNewRelease(release);

      if (_configuration.uploadSourceMaps) {
        if (_configuration.legacyWebSymbolication) {
          await _executeCliForLegacySourceMaps(release: release, dist: dist);
        } else {
          await _executeCliForSourceMaps(release: release, dist: dist);
        }
      } else {
        Log.info('uploadSourceMaps is disabled.');
      }

      if (_configuration.commits.toLowerCase() != 'false') {
        await _executeSetCommits(release);
      } else {
        Log.info('Commit integration is disabled.');
      }

      if (_configuration.finalizeRelease) {
        await _executeFinalizeRelease(release);
      } else {
        Log.info('Release finalization is disabled.');
      }
    } on ExitError catch (e) {
      return e.code;
    }
    return 0;
  }

  Future<void> _executeCliForDebugSymbols() async {
    const taskName = 'uploading debug symbols';
    Log.startingTask(taskName);

    List<String> params = ['debug-files', 'upload'];

    params.addAll(_configuration.logLevelArgs());
    params.addAll(_configuration.orgProjectArgs());

    if (_configuration.uploadSources) {
      params.add('--include-sources');
    } else {
      Log.info('includeSources is disabled, not uploading sources.');
    }

    _addWait(params);

    final fs = injector.get<FileSystem>();
    final debugSymbolPaths =
        enumerateDebugSearchRoots(fs: fs, config: _configuration);
    await for (final path in debugSymbolPaths) {
      if (await fs.directory(path).exists() || await fs.file(path).exists()) {
        await _executeAndLog('Failed to upload symbols', [...params, path]);
      }
    }

    for (final path in await _enumerateSymbolFiles()) {
      await _executeAndLog('Failed to upload symbols', [...params, path]);
    }

    await _tryUploadDartSymbolMap();

    Log.taskCompleted(taskName);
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
    const taskName = 'uploading Dart symbol map(s)';
    Log.startingTask(taskName);

    try {
      final fs = injector.get<FileSystem>();
      await uploadDartSymbolMap(fs: fs, config: _configuration);
    } catch (e) {
      Log.error('Dart symbol map upload failed: $e');
    } finally {
      Log.taskCompleted(taskName);
    }
  }

  Future<void> _executeNewRelease(String release) async {
    await _executeAndLog(
        'Failed to create a new release', _releaseCliParams('create', release));
  }

  Future<void> _executeFinalizeRelease(String release) async {
    await _executeAndLog('Failed to finalize the new release',
        _releaseCliParams('finalize', release));
  }

  Future<void> _executeSetCommits(String release) async {
    final params = _releaseCliParams('set-commits', release);

    if (['auto', 'true', ''].contains(_configuration.commits.toLowerCase())) {
      params.add('--auto');
    } else {
      params.add('--commit');
      params.add(_configuration.commits);
    }

    if (_configuration.ignoreMissing) {
      Log.warn(
          'ignore_missing has no effect: Sentry CLI v4 dropped --ignore-missing.');
    }

    await _executeAndLog('Failed to set commits', params);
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
      Log.warn(
        'Web build directory "${_configuration.webBuildFilesFolder}" does not exist, '
        'skipping $extension enumeration.',
      );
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
        Log.info('Ignoring $relative (matched ignore_web_source_paths)');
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

  Future<bool> _injectDebugIds() async {
    final jsFilePaths = await _findAllJsFilePaths();
    if (jsFilePaths.isEmpty) {
      return false;
    }

    final params = [
      'sourcemap',
      'inject',
      _configuration.webBuildFilesFolder,
      ..._ignoreWebSourcePathsArgs(),
      ..._configuration.logLevelArgs(),
    ];

    return await _executeAndLog('Failed to inject debug ids', params);
  }

  List<String> _ignoreWebSourcePathsArgs() => [
        for (final pattern in _configuration.ignoreWebSourcePaths) ...[
          '--ignore',
          pattern,
        ],
      ];

  Future<void> _uploadSourceMaps(
      {required String release, required String? dist}) async {
    List<String> params = [];

    params.add('--release');
    params.add(release);
    if (dist != null) {
      params.add('--dist');
      params.add(dist);
    }
    _addWait(params);
    _addUrlPrefix(params);

    final sourceMapFiles = await _findAllSourceMapFiles();
    final prefixesToStrip = await _extractPrefixesToStrip(sourceMapFiles);

    if (prefixesToStrip.isEmpty) {
      Log.info('No prefixes to strip found in source maps.');
    }

    for (final prefix in prefixesToStrip) {
      params.add('--strip-prefix');
      params.add(prefix);
    }

    params.addAll(_ignoreWebSourcePathsArgs());
    params.addAll(_configuration.logLevelArgs());
    params.addAll(_configuration.orgProjectArgs());

    await _uploadWebFiles('Failed to sources files', params);
  }

  /// Runs `sentry sourcemap upload` on the web build folder with [params].
  ///
  /// Sentry CLI v4 uploads only JS files and their source maps. To upload the
  /// Dart sources too, the maps are copied to a temporary folder with the
  /// sources embedded as `sourcesContent`, and that folder is uploaded. The
  /// maps in the build folder stay unchanged.
  Future<void> _uploadWebFiles(String errorMessage, List<String> params) async {
    if (!_configuration.uploadSources) {
      await _executeAndLog(errorMessage, [
        'sourcemap',
        'upload',
        _configuration.webBuildFilesFolder,
        ...params,
      ]);
      return;
    }

    final stagingDir = await _stageWebFilesWithDartSources();
    try {
      await _executeAndLog(
          errorMessage, ['sourcemap', 'upload', stagingDir.path, ...params]);
    } finally {
      await stagingDir.delete(recursive: true);
    }
  }

  static final _parentDirPattern = RegExp(r'^(?:\.\./)+');

  /// Copies the JS files and source maps of the web build folder to a
  /// temporary folder, and embeds each Dart source under the project root
  /// that a map references into that map's `sourcesContent`.
  Future<Directory> _stageWebFilesWithDartSources() async {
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

    final jsFiles = await _collectWebFiles<File>(
      extension: '.js',
      builder: (file) => file,
    );
    for (final file in jsFiles) {
      await file.copy((await stagedCopyOf(file)).path);
    }

    var embedded = 0;
    for (final mapFile in await _findAllSourceMapFiles()) {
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
    Log.info('Embedded $embedded Dart source file(s) into the source maps.');

    return stagingDir;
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
    const flutterFragment = '/flutter/packages/flutter/lib/src/';

    for (final sourceMapFile in sourceMapFiles) {
      late final Map<String, dynamic> sourceMap;
      try {
        final content = await sourceMapFile.readAsString();
        sourceMap = jsonDecode(content) as Map<String, dynamic>;
      } catch (e) {
        Log.warn(
            'Prefix Extraction: could not decode source map file ${sourceMapFile.path}');
        continue;
      }

      final sources = sourceMap['sources'];
      if (sources is! List) {
        Log.info(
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
    const taskName = 'uploading source maps';
    Log.startingTask(taskName);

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

    await _uploadWebFiles('Failed to upload source maps', params);

    Log.taskCompleted(taskName);
  }

  Future<void> _executeCliForSourceMaps(
      {required String release, required String? dist}) async {
    const taskName = 'uploading source maps';
    Log.startingTask(taskName);

    final debugIdInjectionSucceeded = await _injectDebugIds();
    if (debugIdInjectionSucceeded) {
      await _uploadSourceMaps(release: release, dist: dist);
    } else {
      Log.warn('Skipping source maps upload. Could not inject debug ids.');
    }

    Log.taskCompleted(taskName);
  }

  void _addUrlPrefix(List<String> releaseDartFilesParams) {
    if (_configuration.urlPrefix != null) {
      if (!_configuration.urlPrefix!.startsWith("~")) {
        Log.error(
            'urlPrefix must start with ~, please update the configuration.');
        return;
      }
      releaseDartFilesParams.add('--url-prefix');
      releaseDartFilesParams.add(_configuration.urlPrefix!);
    }
  }

  Future<bool> _executeAndLog(String errorMessage, List<String> params) async {
    int? exitCode;

    try {
      final process = await injector.get<ProcessManager>().start(
          [_configuration.cliPath!, ...params],
          environment: _configuration.cliEnvironment());

      process.stdout.transform(utf8.decoder).listen((data) {
        Log.info(data.trim());
      });

      process.stderr.transform(utf8.decoder).listen((data) {
        Log.error(data.trim());
      });

      exitCode = await process.exitCode;
    } on Exception catch (exception) {
      Log.error('$errorMessage: \n$exception');
      return false;
    }

    Log.processExitCode(exitCode);
    return exitCode == 0;
  }

  String get _release {
    final configRelease = _configuration.release ?? "";
    if (configRelease.isNotEmpty) {
      // Don't mutate release users provide through env or plugin config.
      return configRelease;
    }

    var release = '';

    release = _configuration.name;

    if (!release.contains('@')) {
      release += '@${_configuration.version}';
    }

    final dist = _dist;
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

  String? get _dist {
    if (_configuration.dist?.isNotEmpty ?? false) {
      return _configuration.dist!;
    }

    if (_configuration.version.contains('+')) {
      final values = _configuration.version.split('+');
      return values.last;
    }
    return null;
  }

  /// Sentry CLI v4 waits for processing by default in CI, so not waiting
  /// needs `--no-wait`.
  void _addWait(List<String> params) {
    params.add(_configuration.waitForProcessing ? '--wait' : '--no-wait');
  }
}
