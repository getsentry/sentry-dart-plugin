import 'dart:convert';
import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

import 'package:file/file.dart';

/// Entries larger than this are not app metadata; refuse them rather than
/// inflating arbitrary data into memory.
const _maxEntrySize = 4 * 1024 * 1024;

const _endOfCentralDirectorySignature = 0x06054b50;
const _centralDirectorySignature = 0x02014b50;
const _localHeaderSignature = 0x04034b50;
const _endOfCentralDirectorySize = 22;
const _maxCommentSize = 0xffff;

/// Reads the entries of the ZIP archive [file] whose names match [select].
///
/// APKs, AABs and IPAs are ZIP archives of hundreds of megabytes, while the
/// metadata lives in one small entry. This reads the central directory and
/// the selected entries only, instead of loading the archive. ZIP64 archives
/// (over 4 GiB) and compression methods other than stored and deflate are
/// rejected with a [FormatException].
Future<Map<String, Uint8List>> readZipEntries(
    File file, bool Function(String name) select) async {
  final input = await file.open();
  try {
    final length = await input.length();
    final tailLength = length < _endOfCentralDirectorySize + _maxCommentSize
        ? length
        : _endOfCentralDirectorySize + _maxCommentSize;
    final tail = await _readAt(input, length - tailLength, tailLength);
    final end = _findEndOfCentralDirectory(tail);
    final entryCount = end.getUint16(10, Endian.little);
    final directorySize = end.getUint32(12, Endian.little);
    final directoryOffset = end.getUint32(16, Endian.little);
    if (entryCount == 0xffff ||
        directorySize == 0xffffffff ||
        directoryOffset == 0xffffffff) {
      throw const FormatException('ZIP64 archives are not supported');
    }
    if (directoryOffset + directorySize > length) {
      throw const FormatException('truncated ZIP central directory');
    }

    final directory = ByteData.sublistView(
        await _readAt(input, directoryOffset, directorySize));
    final entries = <String, Uint8List>{};
    var offset = 0;
    for (var i = 0; i < entryCount; i++) {
      if (directory.getUint32(offset, Endian.little) !=
          _centralDirectorySignature) {
        throw const FormatException('malformed ZIP central directory');
      }
      final method = directory.getUint16(offset + 10, Endian.little);
      final compressedSize = directory.getUint32(offset + 20, Endian.little);
      final size = directory.getUint32(offset + 24, Endian.little);
      final nameLength = directory.getUint16(offset + 28, Endian.little);
      final extraLength = directory.getUint16(offset + 30, Endian.little);
      final commentLength = directory.getUint16(offset + 32, Endian.little);
      final localHeaderOffset = directory.getUint32(offset + 42, Endian.little);
      final name = utf8.decode(
          Uint8List.sublistView(
              directory, offset + 46, offset + 46 + nameLength),
          allowMalformed: true);
      offset += 46 + nameLength + extraLength + commentLength;

      if (!select(name)) continue;
      if (size > _maxEntrySize || compressedSize > _maxEntrySize) {
        throw FormatException('ZIP entry $name is too large');
      }
      final header =
          ByteData.sublistView(await _readAt(input, localHeaderOffset, 30));
      if (header.getUint32(0, Endian.little) != _localHeaderSignature) {
        throw FormatException('malformed ZIP entry $name');
      }
      final dataOffset = localHeaderOffset +
          30 +
          header.getUint16(26, Endian.little) +
          header.getUint16(28, Endian.little);
      final data = await _readAt(input, dataOffset, compressedSize);
      entries[name] = _decompress(name, method, data);
    }
    return entries;
  } on RangeError {
    throw const FormatException('malformed ZIP archive');
  } finally {
    await input.close();
  }
}

Uint8List _decompress(String name, int method, Uint8List data) {
  switch (method) {
    case 0:
      return data;
    case 8:
      final inflated = ZLibDecoder(raw: true).convert(data);
      if (inflated.length > _maxEntrySize) {
        throw FormatException('ZIP entry $name is too large');
      }
      return Uint8List.fromList(inflated);
    default:
      throw FormatException(
          'ZIP entry $name uses unsupported compression method $method');
  }
}

ByteData _findEndOfCentralDirectory(Uint8List tail) {
  final data = ByteData.sublistView(tail);
  for (var i = tail.length - _endOfCentralDirectorySize; i >= 0; i--) {
    if (data.getUint32(i, Endian.little) == _endOfCentralDirectorySignature) {
      return ByteData.sublistView(tail, i);
    }
  }
  throw const FormatException('not a ZIP archive');
}

Future<Uint8List> _readAt(
    RandomAccessFile input, int offset, int length) async {
  await input.setPosition(offset);
  final bytes = await input.read(length);
  if (bytes.length != length) {
    throw const FormatException('truncated ZIP archive');
  }
  return bytes;
}
