import 'dart:io' show gzip;

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:file/file.dart';
import 'package:http/http.dart' as http;
import 'package:sentry_dart_plugin/src/utils/injector.dart';

import '../utils/log.dart';
import 'host_platform.dart';
import 'sources.dart';

class CLISetup {
  final /*CLISources*/ Map<HostPlatform, CLISource> _sources;
  final http.Client Function() _httpClientFactory;

  CLISetup(this._sources, {http.Client Function()? httpClientFactory})
      : _httpClientFactory = httpClientFactory ?? http.Client.new;

  Future<String> download(
    HostPlatform platform,
    String directory,
    String downloadUrlPrefix,
    String? versionOverride,
  ) async {
    final dir = injector.get<FileSystem>().directory(directory);
    await dir.create(recursive: true);
    final file = dir.childFile('sentry${platform.executableExtension}');

    final source = _sources[platform]!;

    if (!await _check(source, file, versionOverride)) {
      await _download(source, file, downloadUrlPrefix, versionOverride);
    }

    return file.path;
  }

  Future<void> check(
    HostPlatform platform,
    String path,
    String downloadUrlPrefix,
    String? versionOverride,
  ) async {
    final file = injector.get<FileSystem>().file(path);
    final source = _sources[platform]!;
    if (!await _check(source, file, versionOverride)) {
      final downloadUrl =
          source.formatDownloadUrl(downloadUrlPrefix, versionOverride);
      Log.current.warn(
          "Download Sentry CLI ${versionOverride ?? source.version} from '$downloadUrl' and update at path '${file.path}'.");
    }
  }

  Future<void> _download(CLISource source, File file, String downloadUrlPrefix,
      String? versionOverride) async {
    final downloadUrl =
        source.formatArchiveUrl(downloadUrlPrefix, versionOverride);
    Log.current.debug(
        "Downloading Sentry CLI ${versionOverride ?? source.version} from $downloadUrl to ${file.path}");

    final archive = file.fileSystem.file('${file.path}.gz');
    try {
      final client = _httpClientFactory();
      try {
        final response = await client.send(http.Request('GET', downloadUrl));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw Exception(
              'Failed to download Sentry CLI from $downloadUrl: HTTP ${response.statusCode}');
        }
        final sink = archive.openWrite();
        await sink.addStream(response.stream);
        await sink.close();
      } finally {
        client.close();
      }

      if (versionOverride == null) {
        final calculated = await _hash(archive);
        if (calculated != source.archiveHash) {
          throw Exception(
              "Failed to download Sentry CLI: $downloadUrl doesn't match the expected checksum ${source.archiveHash} (got $calculated).");
        }
      }

      final sink = file.openWrite();
      await sink.addStream(archive.openRead().transform(gzip.decoder));
      await sink.close();
    } catch (_) {
      if (await file.exists()) {
        await file.delete();
      }
      rethrow;
    } finally {
      if (await archive.exists()) {
        await archive.delete();
      }
    }

    if (!await _check(source, file, versionOverride)) {
      await file.delete();
      throw Exception(
          "Failed to download Sentry CLI: downloaded file doesn't match the expected checksum.");
    }
    Log.current.debug("Sentry CLI downloaded successfully.");
  }

  Future<bool> _check(
      CLISource source, File file, String? versionOverride) async {
    if (!await file.exists()) {
      return false;
    }
    if (versionOverride != null) {
      Log.current.debug(
          "Sentry CLI binary checksum verification skipped due to version override.");
      return true;
    }

    final calculated = await _hash(file);
    final expected = source.hash;
    if (calculated != expected) {
      Log.current.warn(
          "Sentry CLI checksum mismatch on ${file.path} - expected $expected but got $calculated.");
      return false;
    }

    Log.current.debug(
        "Verified sentry-cli ${source.version} at ${file.path} (SHA-256 $calculated).");
    return true;
  }

  Future<String> _hash(File file) async {
    var output = AccumulatorSink<Digest>();
    var input = sha256.startChunkedConversion(output);
    final stream = file.openRead();
    await for (final chunk in stream) {
      input.add(chunk);
    }
    input.close();
    return output.events.single.toString();
  }
}
