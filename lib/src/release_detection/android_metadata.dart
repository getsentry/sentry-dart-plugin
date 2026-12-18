import 'dart:convert';
import 'dart:typed_data';

import 'app_metadata.dart';

const _androidNamespace = 'http://schemas.android.com/apk/res/android';
final _integer = RegExp(r'^-?[0-9]+$');

/// Returns the metadata of each APK listed in a Gradle `output-metadata.json`,
/// keyed by its file name.
///
/// Gradle writes this file next to the APKs it builds, with the final
/// application ID, version name and version code of each one, including
/// flavor suffixes, build-time overrides and per-ABI version codes.
Map<String, AppMetadata> readApkOutputMetadata(String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    throw const FormatException('invalid JSON');
  }
  if (decoded is! Map) {
    throw const FormatException('expected a JSON object');
  }
  final applicationId = decoded['applicationId'];
  final elements = decoded['elements'];
  if (applicationId is! String || elements is! List) {
    throw const FormatException('missing applicationId or elements');
  }
  final result = <String, AppMetadata>{};
  for (final element in elements) {
    final outputFile = element is Map ? element['outputFile'] : null;
    if (outputFile is! String) {
      throw const FormatException('element without outputFile');
    }
    final versionCode = element['versionCode'];
    final versionName = element['versionName'];
    if (versionCode != null && versionCode is! int) {
      throw FormatException('invalid versionCode of $outputFile');
    }
    if (versionName != null && versionName is! String) {
      throw FormatException('invalid versionName of $outputFile');
    }
    result[outputFile] = AppMetadata(
      packageName: applicationId,
      version: versionName as String?,
      buildNumber: versionCode?.toString(),
    );
  }
  return result;
}

/// Reads the base module manifest of an Android App Bundle
/// (`base/manifest/AndroidManifest.xml`).
///
/// Bundles store it as an aapt2 protocol buffer, an `XmlNode` from
/// https://android.googlesource.com/platform/frameworks/base/+/main/tools/aapt2/Resources.proto.
/// Only the attributes of the root `<manifest>` element are read.
AppMetadata readBundleManifest(Uint8List bytes) {
  try {
    final element = _ProtoField.firstBytes(bytes, 1);
    if (element == null ||
        _string(_ProtoField.firstBytes(element, 3)) != 'manifest') {
      throw const FormatException('no <manifest> element');
    }
    String? packageName;
    String? versionName;
    String? versionCode;
    for (final field in _ProtoField.parse(element)) {
      if (field.number != 4 || field.bytes == null) continue;
      final attribute = field.bytes!;
      final namespace = _string(_ProtoField.firstBytes(attribute, 1)) ?? '';
      final name = _string(_ProtoField.firstBytes(attribute, 2));
      if (namespace.isEmpty && name == 'package') {
        packageName = _attributeValue(attribute, name!);
      } else if (namespace == _androidNamespace && name == 'versionName') {
        versionName = _attributeValue(attribute, name!);
      } else if (namespace == _androidNamespace && name == 'versionCode') {
        versionCode = _attributeValue(attribute, name!);
        if (versionCode != null && !_integer.hasMatch(versionCode)) {
          throw FormatException('invalid versionCode $versionCode');
        }
      }
    }
    return AppMetadata(
        packageName: packageName,
        version: versionName,
        buildNumber: versionCode);
  } on RangeError {
    throw const FormatException('truncated protobuf manifest');
  }
}

/// The raw attribute value, or its compiled string or integer form.
String? _attributeValue(Uint8List attribute, String name) {
  final value = _string(_ProtoField.firstBytes(attribute, 3)) ?? '';
  if (value.startsWith('@')) {
    throw FormatException('$name refers to resource $value');
  }
  if (value.isNotEmpty) return value;
  final item = _ProtoField.firstBytes(attribute, 6);
  if (item == null) return null;
  final string =
      _ProtoField.firstBytes(item, 2) ?? _ProtoField.firstBytes(item, 3);
  if (string != null) return _string(_ProtoField.firstBytes(string, 1));
  final primitive = _ProtoField.firstBytes(item, 7);
  if (primitive != null) {
    for (final field in _ProtoField.parse(primitive)) {
      // int_decimal_value and int_hexadecimal_value
      if ((field.number == 6 || field.number == 7) && field.bytes == null) {
        return field.varint.toSigned(32).toString();
      }
    }
  }
  if (_ProtoField.firstBytes(item, 1) != null) {
    throw FormatException('$name refers to a resource');
  }
  return null;
}

String? _string(Uint8List? bytes) =>
    bytes == null ? null : utf8.decode(bytes, allowMalformed: true);

/// A field of a protocol buffer message: a varint, or the bytes of a
/// length-delimited value.
class _ProtoField {
  _ProtoField(this.number, this.varint, this.bytes);

  final int number;
  final int varint;
  final Uint8List? bytes;

  static Uint8List? firstBytes(Uint8List message, int number) {
    for (final field in parse(message)) {
      if (field.number == number && field.bytes != null) return field.bytes;
    }
    return null;
  }

  static Iterable<_ProtoField> parse(Uint8List message) sync* {
    var offset = 0;
    int readVarint() {
      var result = 0;
      var shift = 0;
      while (true) {
        final byte = message[offset++];
        if (shift < 64) result |= (byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return result;
        shift += 7;
        if (shift >= 70) throw const FormatException('invalid varint');
      }
    }

    while (offset < message.length) {
      final key = readVarint();
      final number = key >> 3;
      switch (key & 7) {
        case 0:
          yield _ProtoField(number, readVarint(), null);
          break;
        case 1:
          offset += 8;
          break;
        case 2:
          final length = readVarint();
          if (length < 0 || offset + length > message.length) {
            throw const FormatException('truncated protobuf field');
          }
          yield _ProtoField(number, 0,
              Uint8List.sublistView(message, offset, offset + length));
          offset += length;
          break;
        case 5:
          offset += 4;
          break;
        default:
          throw const FormatException('unsupported protobuf wire type');
      }
    }
    if (offset > message.length) {
      throw const FormatException('truncated protobuf message');
    }
  }
}
