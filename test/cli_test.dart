import 'dart:convert';
import 'dart:io' show gzip;

import 'package:crypto/crypto.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:file/memory.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'package:sentry_dart_plugin/src/utils/injector.dart';
import 'package:sentry_dart_plugin/src/cli/_sources.dart';
import 'package:sentry_dart_plugin/src/cli/host_platform.dart';
import 'package:sentry_dart_plugin/src/cli/setup.dart';
import 'package:sentry_dart_plugin/src/cli/sources.dart';

void main() {
  final sources = currentCLISources;
  final platforms = HostPlatform.values;
  // These tests download the real binaries to verify the generated URLs and
  // checksums. Each binary is over 100 MB, which the in-memory file system
  // copies on every write, so they use a temporary folder on disk.
  const downloadTimeout = Timeout(Duration(minutes: 2));

  Future<void> expectDownload(HostPlatform platform, String? version) async {
    const fs = LocalFileSystem();
    injector.registerSingleton<FileSystem>(() => fs, override: true);
    final tempDir = fs.systemTempDirectory.createTempSync('sentry_cli_test');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final directory = '${tempDir.path}/.dart_tool/pub/bin/sentry_dart_plugin';

    final file = await CLISetup(sources).download(
      platform,
      directory,
      'https://downloads.sentry-cdn.com/sentry-cli',
      version,
    );
    final suffix = platform.name.startsWith('windows') ? '.exe' : '';
    expect(file, '$directory/sentry$suffix');
    expect(fs.file(file).existsSync(), isTrue);
  }

  for (var platform in platforms) {
    test(platform.name, () => expectDownload(platform, null),
        timeout: downloadTimeout);

    // v4 file names only exist for v4 versions.
    test('version override', () => expectDownload(platform, '4.0.0'),
        timeout: downloadTimeout);
  }

  group('download failures', () {
    const platform = HostPlatform.linuxX64;
    const directory = '.dart_tool/pub/bin/sentry_dart_plugin';
    final body = utf8.encode('sentry');
    final archive = gzip.encode(body);
    final hash = sha256.convert(body).toString();
    final archiveHash = sha256.convert(archive).toString();
    final otherHash = sha256.convert(utf8.encode('something else')).toString();
    late MemoryFileSystem fs;
    late List<Uri> requests;

    setUp(() {
      fs = MemoryFileSystem.test();
      injector.registerSingleton<FileSystem>(() => fs, override: true);
      requests = [];
    });

    CLISetup setupWith(http.Response response,
        {required String hash, required String archiveHash}) {
      return CLISetup(
        {platform: CLISource('sentry-linux-x64', '1.0.0', hash, archiveHash)},
        httpClientFactory: () => MockClient((request) async {
          requests.add(request.url);
          return response;
        }),
      );
    }

    void expectNoFiles() {
      expect(fs.file('$directory/sentry').existsSync(), isFalse);
      expect(fs.file('$directory/sentry.gz').existsSync(), isFalse);
    }

    test('throws on non-2xx response', () async {
      final cliSetup = setupWith(http.Response('not found', 404),
          hash: hash, archiveHash: archiveHash);

      await expectLater(
        cliSetup.download(platform, directory, 'https://example.com', null),
        throwsA(isA<Exception>()
            .having((e) => e.toString(), 'message', contains('HTTP 404'))),
      );
      expectNoFiles();
    });

    test('throws and deletes the files on archive checksum mismatch', () async {
      final cliSetup = setupWith(http.Response.bytes(archive, 200),
          hash: hash, archiveHash: otherHash);

      await expectLater(
        cliSetup.download(platform, directory, 'https://example.com', null),
        throwsA(isA<Exception>()
            .having((e) => e.toString(), 'message', contains('checksum'))),
      );
      expectNoFiles();
    });

    test('throws and deletes the files on binary checksum mismatch', () async {
      final cliSetup = setupWith(http.Response.bytes(archive, 200),
          hash: otherHash, archiveHash: archiveHash);

      await expectLater(
        cliSetup.download(platform, directory, 'https://example.com', null),
        throwsA(isA<Exception>()
            .having((e) => e.toString(), 'message', contains('checksum'))),
      );
      expectNoFiles();
    });

    test('downloads and unpacks the gzipped binary', () async {
      final cliSetup = setupWith(http.Response.bytes(archive, 200),
          hash: hash, archiveHash: archiveHash);

      final file = await cliSetup.download(
          platform, directory, 'https://example.com', null);
      expect(requests.map((url) => url.toString()),
          ['https://example.com/1.0.0/sentry-linux-x64.gz']);
      expect(fs.file(file).readAsBytesSync(), body);
      expect(fs.file('$directory/sentry.gz').existsSync(), isFalse);
    });
  });

  test('download URLs ignore a trailing slash in the prefix', () {
    final source = CLISource('sentry-linux-x64', '4.0.0', 'hash', 'gz');
    expect(
      source
          .formatDownloadUrl('https://example.com/sentry-cli/', null)
          .toString(),
      'https://example.com/sentry-cli/4.0.0/sentry-linux-x64',
    );
    expect(
      source
          .formatArchiveUrl('https://example.com/sentry-cli/', null)
          .toString(),
      'https://example.com/sentry-cli/4.0.0/sentry-linux-x64.gz',
    );
  });
}
