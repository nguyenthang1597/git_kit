import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:git_kit/src/core/git_object_id.dart';
import 'package:git_kit/src/objects/git_object_type.dart';

final _windowsDrivePathPattern = RegExp(r'^[A-Za-z]:[\\/]');
final _windowsDriveOnlyPattern = RegExp(r'^[A-Za-z]:$');
const _hexDigits = [
  0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, // 0-7
  0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, // 8-9, a-f
];

/// Returns whether [path] is an absolute filesystem path for the current OS.
bool isAbsoluteFilePath(String path) =>
    path.startsWith(Platform.pathSeparator) ||
    (Platform.isWindows &&
        (_windowsDrivePathPattern.hasMatch(path) || path.startsWith(r'\\')));

/// Resolves [targetPath] against [baseDirectoryPath] and normalizes `.` and
/// `..` segments without requiring the target path to exist on disk.
String resolveFilePath(String baseDirectoryPath, String targetPath) {
  final combined = isAbsoluteFilePath(targetPath)
      ? targetPath
      : '$baseDirectoryPath${Platform.pathSeparator}$targetPath';
  return normalizeFilePath(combined);
}

/// Normalizes path separators and `.` / `..` segments in [path].
String normalizeFilePath(String path) {
  final separator = Platform.pathSeparator;
  var prefix = '';
  var remainder = path;

  if (Platform.isWindows) {
    final normalized = path.replaceAll('/', r'\');
    if (normalized.startsWith(r'\\')) {
      final parts = normalized.substring(2).split(r'\');
      if (parts.length >= 2) {
        prefix = '\\\\${parts[0]}\\${parts[1]}\\';
        remainder = parts.skip(2).join(r'\');
      } else {
        prefix = r'\\';
        remainder = normalized.substring(2);
      }
    } else if (_windowsDrivePathPattern.hasMatch(normalized)) {
      prefix = '${normalized.substring(0, 2)}\\';
      remainder = normalized.substring(3);
    } else if (_windowsDriveOnlyPattern.hasMatch(normalized)) {
      return normalized;
    } else if (normalized.startsWith(r'\')) {
      prefix = r'\';
      remainder = normalized.substring(1);
    }
  } else if (path.startsWith('/')) {
    prefix = '/';
    remainder = path.substring(1);
  }

  final rawSegments = Platform.isWindows
      ? remainder.split(r'\')
      : remainder.split('/');
  final resolved = <String>[];
  for (final segment in rawSegments) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (resolved.isNotEmpty && resolved.last != '..') {
        resolved.removeLast();
      } else if (prefix.isEmpty) {
        resolved.add('..');
      }
    } else {
      resolved.add(segment);
    }
  }

  if (resolved.isEmpty) return prefix.isEmpty ? '.' : prefix;
  return '$prefix${resolved.join(separator)}';
}

/// Compares two byte sequences for element-wise equality.
bool bytesEqual(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

/// Encodes [length] bytes starting at [offset] in [bytes] as lowercase hex.
String bytesToHex(List<int> bytes, {int offset = 0, int? length}) {
  final count = length ?? (bytes.length - offset);
  final out = Uint8List(count * 2);
  for (var index = 0; index < count; index++) {
    final byte = bytes[offset + index];
    out[index * 2] = _hexDigits[(byte >> 4) & 0x0f];
    out[index * 2 + 1] = _hexDigits[byte & 0x0f];
  }
  return ascii.decode(out);
}

/// Returns the `crypto` [Hash] implementation for [algorithm].
Hash hashForAlgorithm(GitHashAlgorithm algorithm) => switch (algorithm) {
  GitHashAlgorithm.sha1 => sha1,
  GitHashAlgorithm.sha256 => sha256,
};

/// Computes the Git object ID for [type] and [content] without concatenating
/// the header and body into a new buffer.
GitObjectId hashGitObjectContent(
  GitObjectType type,
  List<int> content, {
  required GitHashAlgorithm algorithm,
}) {
  final digestSink = DigestSink();
  hashForAlgorithm(algorithm).startChunkedConversion(digestSink)
    ..add(ascii.encode('${type.name} ${content.length}\x00'))
    ..add(content)
    ..close();
  return GitObjectId.parse(digestSink.value.toString(), algorithm: algorithm);
}

/// Captures the final [Digest] emitted by a chunked `crypto` hash sink.
final class DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest value) => this.value = value;

  @override
  void close() {}
}
