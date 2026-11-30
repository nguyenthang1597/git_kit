import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

final _windowsDrivePathPattern = RegExp(r'^[A-Za-z]:[\\/]');
const _hexDigits = [
  0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, // 0-7
  0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, // 8-9, a-f
];

/// Returns whether [path] is an absolute filesystem path for the current OS.
bool isAbsoluteFilePath(String path) =>
    path.startsWith(Platform.pathSeparator) ||
    (Platform.isWindows &&
        (_windowsDrivePathPattern.hasMatch(path) || path.startsWith(r'\\')));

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
