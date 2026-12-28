import 'dart:convert';
import 'dart:typed_data';

/// Returns the string values of the top-level dictionary of a property list.
///
/// Reads the binary format, which Xcode writes into compiled app bundles, and
/// the XML format, which archives and some build settings use. Values that
/// are not strings are left out. Throws a [FormatException] for anything that
/// is not a property list with a top-level dictionary.
Map<String, String> readPropertyListStrings(Uint8List bytes) {
  if (_startsWith(bytes, 'bplist00')) {
    return _BinaryPropertyList(bytes).topLevelStrings();
  }
  return _readXmlPropertyListStrings(utf8.decode(bytes, allowMalformed: true));
}

bool _startsWith(Uint8List bytes, String prefix) {
  if (bytes.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix.codeUnitAt(i)) return false;
  }
  return true;
}

/// See https://opensource.apple.com/source/CF/CF-1153.18/CFBinaryPList.c for
/// the format.
class _BinaryPropertyList {
  _BinaryPropertyList(this._bytes) : _data = ByteData.sublistView(_bytes);

  final Uint8List _bytes;
  final ByteData _data;

  Map<String, String> topLevelStrings() {
    try {
      final trailer = _bytes.length - 32;
      final offsetSize = _bytes[trailer + 6];
      final referenceSize = _bytes[trailer + 7];
      final objectCount = _uint(trailer + 8, 8);
      final topObject = _uint(trailer + 16, 8);
      final offsetTable = _uint(trailer + 24, 8);
      int objectOffset(int reference) {
        if (reference >= objectCount) {
          throw const FormatException('invalid object reference');
        }
        return _uint(offsetTable + reference * offsetSize, offsetSize);
      }

      final dictionary = objectOffset(topObject);
      final marker = _bytes[dictionary];
      if (marker >> 4 != 0xd) {
        throw const FormatException('top-level object is not a dictionary');
      }
      final count = _length(dictionary);
      final result = <String, String>{};
      for (var i = 0; i < count.value; i++) {
        final keyReference =
            _uint(count.start + i * referenceSize, referenceSize);
        final valueReference = _uint(
            count.start + (count.value + i) * referenceSize, referenceSize);
        final key = _string(objectOffset(keyReference));
        final value = _string(objectOffset(valueReference));
        if (key != null && value != null) result[key] = value;
      }
      return result;
    } on RangeError {
      throw const FormatException('truncated binary property list');
    }
  }

  /// Decodes an ASCII or UTF-16 string object, or returns null for any other
  /// object type.
  String? _string(int offset) {
    final type = _bytes[offset] >> 4;
    if (type != 0x5 && type != 0x6) return null;
    final length = _length(offset);
    if (type == 0x5) {
      return latin1.decode(Uint8List.sublistView(
          _bytes, length.start, length.start + length.value));
    }
    final units = List<int>.generate(
        length.value, (i) => _data.getUint16(length.start + i * 2));
    return String.fromCharCodes(units);
  }

  /// Reads the length in the low nibble of the marker at [offset], or the
  /// integer object that follows it when the nibble is 0xf.
  _Length _length(int offset) {
    final nibble = _bytes[offset] & 0xf;
    if (nibble != 0xf) return _Length(nibble, offset + 1);
    final intMarker = _bytes[offset + 1];
    if (intMarker >> 4 != 0x1) {
      throw const FormatException('invalid length in binary property list');
    }
    final size = 1 << (intMarker & 0xf);
    return _Length(_uint(offset + 2, size), offset + 2 + size);
  }

  int _uint(int offset, int size) {
    var value = 0;
    for (var i = 0; i < size; i++) {
      value = (value << 8) | _bytes[offset + i];
    }
    if (value < 0) {
      throw const FormatException('integer out of range');
    }
    return value;
  }
}

class _Length {
  _Length(this.value, this.start);

  final int value;

  /// Offset of the first byte after the length.
  final int start;
}

final _xmlToken = RegExp(r'<[^>]*>|[^<]+');
final _xmlEntity = RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|lt|gt|amp|quot|apos);');

Map<String, String> _readXmlPropertyListStrings(String xml) {
  final tokens = _xmlToken
      .allMatches(xml)
      .map((m) => m[0]!)
      .where((t) => !t.startsWith('<?') && !t.startsWith('<!'))
      .where((t) => t.startsWith('<') || t.trim().isNotEmpty)
      .toList();
  final start = tokens.indexWhere((t) => _tagName(t) == 'plist');
  if (start < 0 ||
      start + 1 >= tokens.length ||
      _tagName(tokens[start + 1]) != 'dict' ||
      tokens[start + 1].endsWith('/>')) {
    throw const FormatException('not a property list with a dictionary');
  }
  final result = <String, String>{};
  var depth = 0;
  String? key;
  for (var i = start + 1; i < tokens.length; i++) {
    final token = tokens[i];
    final name = _tagName(token);
    if (name == null) continue;
    final closing = token.startsWith('</');
    final empty = token.endsWith('/>');
    if (name == 'dict' || name == 'array') {
      if (empty) {
        key = null;
      } else if (closing) {
        depth--;
        if (depth == 0) return result;
      } else {
        if (depth == 1) key = null;
        depth++;
      }
      continue;
    }
    if (depth != 1 || closing) continue;
    final text =
        empty || i + 1 >= tokens.length || tokens[i + 1].startsWith('<')
            ? ''
            : _decodeEntities(tokens[i + 1]);
    if (name == 'key') {
      key = text;
    } else {
      if (name == 'string' && key != null) result[key] = text;
      key = null;
    }
  }
  throw const FormatException('unterminated property list dictionary');
}

String? _tagName(String token) {
  if (!token.startsWith('<')) return null;
  final match = RegExp(r'^</?([A-Za-z]+)').firstMatch(token);
  return match?[1];
}

String _decodeEntities(String text) =>
    text.replaceAllMapped(_xmlEntity, (match) {
      final entity = match[1]!;
      switch (entity) {
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'amp':
          return '&';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
      }
      final code = entity.startsWith('#x')
          ? int.parse(entity.substring(2), radix: 16)
          : int.parse(entity.substring(1));
      return String.fromCharCode(code);
    });
