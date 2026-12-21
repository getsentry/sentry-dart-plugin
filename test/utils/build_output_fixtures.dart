import 'dart:convert';
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

import 'package:file/file.dart';

/// Writes Android and iOS build outputs where `flutter build` puts them.
class BuildOutputFixtures {
  BuildOutputFixtures(this.fs, {this.buildDir = 'build'});

  final FileSystem fs;
  final String buildDir;

  String get _android => fs.path.join(buildDir, 'app', 'outputs');
  String get _ios => fs.path.join(buildDir, 'ios');

  /// Gradle's APKs for one variant with their `output-metadata.json`, and
  /// Flutter's copies of them in `flutter-apk`, renamed the way Flutter does
  /// (`app<-abi><-flavor>-<buildType>.apk`). Returns the copies.
  ///
  /// With [abis], writes one APK per ABI, as `--split-per-abi` does, each
  /// with the version code in [abiVersionCodes] or [versionCode].
  List<String> apk({
    String applicationId = 'com.example.shop',
    String? versionName = '1.2.0',
    int? versionCode = 42,
    String? flavor,
    String buildType = 'release',
    List<String> abis = const [],
    Map<String, int> abiVersionCodes = const {},
  }) {
    final directory = fs.path
        .joinAll([_android, 'apk', if (flavor != null) flavor, buildType]);
    final elements = <Map<String, Object>>[];
    final copies = <String>[];
    for (final abi in abis.isEmpty ? <String?>[null] : abis) {
      final gradleName = [
        'app',
        if (flavor != null) flavor,
        if (abi != null) abi,
        buildType
      ].join('-');
      final flutterName = [
        'app',
        if (abi != null) abi,
        if (flavor != null) flavor.toLowerCase(),
        buildType
      ].join('-');
      final code = abiVersionCodes[abi] ?? versionCode;
      // Distinct content per APK, so a copy only matches its original.
      final content = utf8.encode('$applicationId $gradleName $code');
      _write(fs.path.join(directory, '$gradleName.apk'), content);
      copies.add(_write(
          fs.path.join(_android, 'flutter-apk', '$flutterName.apk'), content));
      elements.add({
        'type': abi == null ? 'SINGLE' : 'ONE_OF_MANY',
        'filters': [
          if (abi != null) {'filterType': 'ABI', 'value': abi}
        ],
        'attributes': [],
        if (code != null) 'versionCode': code,
        if (versionName != null) 'versionName': versionName,
        'outputFile': '$gradleName.apk',
      });
    }
    _write(
        fs.path.join(directory, 'output-metadata.json'),
        utf8.encode(jsonEncode({
          'version': 3,
          'artifactType': {'type': 'APK', 'kind': 'Directory'},
          'applicationId': applicationId,
          'variantName': flavor == null
              ? buildType
              : '$flavor${buildType[0].toUpperCase()}${buildType.substring(1)}',
          'elements': elements,
          'elementType': 'File',
        })));
    return copies;
  }

  /// An Android App Bundle in `bundle/<variant>`, with [manifest] as its
  /// base module manifest (see [bundleManifest]), or none.
  String appBundle({String variant = 'release', Uint8List? manifest}) {
    final name = variant == 'release' ? 'app-release.aab' : 'app-$variant.aab';
    return _write(
        fs.path.join(_android, 'bundle', variant, name),
        zipArchive({
          'BundleConfig.pb': [0],
          if (manifest != null) 'base/manifest/AndroidManifest.xml': manifest,
          'base/dex/classes.dex': utf8.encode('dex\n035'),
        }));
  }

  /// `Runner.app` in `ios/<directory>`, with an embedded framework and
  /// extension whose own Info.plist must be ignored.
  String app({String directory = 'iphoneos', Uint8List? infoPlist}) {
    final app = fs.path.join(_ios, directory, 'Runner.app');
    _writeAppBundle(app, infoPlist ?? xmlInfoPlist());
    return app;
  }

  /// `Runner.xcarchive` in `ios/archive`, as `flutter build ipa` writes it.
  String xcarchive({Uint8List? infoPlist, bool withApp = true}) {
    final archive = fs.path.join(_ios, 'archive', 'Runner.xcarchive');
    // The archive's own Info.plist describes the archive, not the app.
    _write(
        fs.path.join(archive, 'Info.plist'),
        xmlPropertyList(
            {'Name': 'Runner', 'SchemeName': 'Runner', 'Version': '9.9'}));
    if (withApp) {
      _writeAppBundle(
          fs.path.join(archive, 'Products', 'Applications', 'Runner.app'),
          infoPlist ?? xmlInfoPlist());
    } else {
      fs
          .directory(fs.path.join(archive, 'Products'))
          .createSync(recursive: true);
    }
    return archive;
  }

  /// An IPA in `ios/ipa`, with [infoPlists] as the Info.plist of each app in
  /// `Payload`.
  String ipa({List<Uint8List>? infoPlists, String name = 'Runner.ipa'}) {
    final plists = infoPlists ?? [xmlInfoPlist()];
    return _write(
        fs.path.join(_ios, 'ipa', name),
        zipArchive({
          for (var i = 0; i < plists.length; i++) ...{
            'Payload/Runner$i.app/Info.plist': plists[i],
            'Payload/Runner$i.app/Frameworks/App.framework/Info.plist':
                xmlInfoPlist(bundleId: 'io.flutter.flutter.app'),
            'Payload/Runner$i.app/PlugIns/Share.appex/Info.plist':
                xmlInfoPlist(bundleId: 'com.example.shop.share'),
          },
          'Symbols/ABC.symbols': [1, 2, 3],
        }));
  }

  void _writeAppBundle(String app, Uint8List infoPlist) {
    _write(fs.path.join(app, 'Info.plist'), infoPlist);
    _write(fs.path.join(app, 'Frameworks', 'App.framework', 'Info.plist'),
        xmlInfoPlist(bundleId: 'io.flutter.flutter.app', version: '1.0'));
    _write(fs.path.join(app, 'PlugIns', 'Share.appex', 'Info.plist'),
        xmlInfoPlist(bundleId: 'com.example.shop.share', build: '7'));
  }

  String _write(String path, List<int> bytes) {
    fs.file(path)
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return path;
  }
}

/// An iOS app's Info.plist in XML format.
Uint8List xmlInfoPlist({
  String? bundleId = 'com.example.shop',
  String? version = '1.2.0',
  String? build = '42',
  String? displayName,
}) =>
    xmlPropertyList({
      'CFBundleDevelopmentRegion': r'$(DEVELOPMENT_LANGUAGE)',
      if (displayName != null) 'CFBundleDisplayName': displayName,
      'CFBundleExecutable': 'Runner',
      if (bundleId != null) 'CFBundleIdentifier': bundleId,
      'CFBundleName': 'shop',
      if (version != null) 'CFBundleShortVersionString': version,
      if (build != null) 'CFBundleVersion': build,
    });

Uint8List xmlPropertyList(Map<String, String> values) {
  String escape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
  final entries = values.entries
      .map((e) =>
          '\t<key>${escape(e.key)}</key>\n\t<string>${escape(e.value)}</string>')
      .join('\n');
  return Uint8List.fromList(utf8.encode('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
$entries
</dict>
</plist>
'''));
}

const _androidNamespace = 'http://schemas.android.com/apk/res/android';

/// An aapt2 protobuf `XmlNode` for an AndroidManifest.xml root element, as
/// stored in app bundles. With [compiledVersionCode], the version code is
/// only stored as a compiled integer, without the raw string.
/// [rawVersionCode] stores an arbitrary raw version code instead.
Uint8List bundleManifest({
  String? package = 'com.example.shop',
  String? versionName = '1.2.0',
  int? versionCode = 42,
  bool compiledVersionCode = false,
  String? rawVersionCode,
  String rootElement = 'manifest',
}) {
  List<int> attribute(String namespace, String name, String value,
          {List<int>? compiledItem}) =>
      [
        if (namespace.isNotEmpty) ..._protoString(1, namespace),
        ..._protoString(2, name),
        if (value.isNotEmpty) ..._protoString(3, value),
        if (compiledItem != null) ..._protoBytes(6, compiledItem),
      ];
  final element = [
    ..._protoBytes(1,
        [..._protoString(1, 'android'), ..._protoString(2, _androidNamespace)]),
    ..._protoString(3, rootElement),
    if (rawVersionCode != null)
      ..._protoBytes(
          4, attribute(_androidNamespace, 'versionCode', rawVersionCode))
    else if (versionCode != null)
      ..._protoBytes(
          4,
          attribute(_androidNamespace, 'versionCode',
              compiledVersionCode ? '' : '$versionCode',
              // Item.prim.int_decimal_value
              compiledItem: _protoBytes(
                  7, [..._protoVarint(6 << 3), ..._protoVarint(versionCode)]))),
    if (versionName != null)
      ..._protoBytes(
          4, attribute(_androidNamespace, 'versionName', versionName)),
    if (package != null) ..._protoBytes(4, attribute('', 'package', package)),
    ..._protoBytes(5, _protoBytes(1, _protoString(3, 'application'))),
  ];
  return Uint8List.fromList(_protoBytes(1, element));
}

List<int> _protoString(int number, String value) =>
    _protoBytes(number, utf8.encode(value));

List<int> _protoBytes(int number, List<int> bytes) =>
    [..._protoVarint(number << 3 | 2), ..._protoVarint(bytes.length), ...bytes];

List<int> _protoVarint(int value) {
  final bytes = <int>[];
  do {
    var byte = value & 0x7f;
    value >>= 7;
    if (value != 0) byte |= 0x80;
    bytes.add(byte);
  } while (value != 0);
  return bytes;
}

/// A ZIP archive with [entries], deflated unless [deflate] is false.
Uint8List zipArchive(Map<String, List<int>> entries, {bool deflate = true}) {
  final out = BytesBuilder();
  final directory = BytesBuilder();
  void u16(BytesBuilder b, int v) => b.add([v & 0xff, v >> 8 & 0xff]);
  void u32(BytesBuilder b, int v) =>
      b.add([v & 0xff, v >> 8 & 0xff, v >> 16 & 0xff, v >> 24 & 0xff]);

  for (final entry in entries.entries) {
    final name = utf8.encode(entry.key);
    final data =
        deflate ? ZLibEncoder(raw: true).convert(entry.value) : entry.value;
    final crc = _crc32(entry.value);
    final offset = out.length;
    void header(BytesBuilder b, {required bool central}) {
      u32(b, central ? 0x02014b50 : 0x04034b50);
      if (central) u16(b, 20);
      u16(b, 20);
      u16(b, 0x0800);
      u16(b, deflate ? 8 : 0);
      u16(b, 0);
      u16(b, 0);
      u32(b, crc);
      u32(b, data.length);
      u32(b, entry.value.length);
      u16(b, name.length);
      u16(b, 0);
      if (central) {
        u16(b, 0);
        u16(b, 0);
        u16(b, 0);
        u32(b, 0);
        u32(b, offset);
      }
      b.add(name);
    }

    header(out, central: false);
    out.add(data);
    header(directory, central: true);
  }
  final directoryOffset = out.length;
  final directorySize = directory.length;
  out.add(directory.takeBytes());
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, entries.length);
  u16(out, entries.length);
  u32(out, directorySize);
  u32(out, directoryOffset);
  u16(out, 0);
  return out.takeBytes();
}

int _crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var i = 0; i < 8; i++) {
      crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}
