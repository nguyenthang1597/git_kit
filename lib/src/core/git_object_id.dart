import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

enum GitHashAlgorithm {
  sha1,
  sha256;

  int get digestLength => switch (this) {
    sha1 => 20,
    sha256 => 32,
  };

  String get gitName => name;

  static GitHashAlgorithm parse(String value) => switch (value.toLowerCase()) {
    'sha1' => sha1,
    'sha256' => sha256,
    _ => throw FormatException('Unsupported Git object format: $value'),
  };
}

final kIDRegex = RegExp(r'^[0-9a-f]+$');

@immutable
class GitObjectId {
  const new _({required this.hex, required this.algorithm});
  factory hash(
    List<int> serialized, {
    GitHashAlgorithm algorithm = GitHashAlgorithm.sha1,
  }) {
    final digest = switch (algorithm) {
      GitHashAlgorithm.sha1 => sha1.convert(serialized),
      GitHashAlgorithm.sha256 => sha256.convert(serialized),
    };

    return GitObjectId._(hex: digest.toString(), algorithm: algorithm);
  }
  factory parse(
    String value, {
    GitHashAlgorithm algorithm = GitHashAlgorithm.sha1,
  }) {
    final expectedLength = algorithm.digestLength * 2;

    if (value.length != expectedLength || !kIDRegex.hasMatch(value)) {
      throw FormatException('Invalid Git object ID: $value');
    }

    return GitObjectId._(hex: value, algorithm: algorithm);
  }

  final GitHashAlgorithm algorithm;
  final String hex;

  @override
  bool operator ==(Object other) =>
      other is GitObjectId && other.hex == hex && other.algorithm == algorithm;
  @override
  int get hashCode => Object.hash(hex, algorithm);
  @override
  String toString() => hex;

  int get byteLength => hex.length ~/ 2;
  List<int> toBytes() {
    final bytes = Uint8List(byteLength);
    for (var index = 0; index < byteLength; index++) {
      final high = _hexNibble(hex.codeUnitAt(index * 2));
      final low = _hexNibble(hex.codeUnitAt(index * 2 + 1));
      bytes[index] = (high << 4) | low;
    }
    return bytes;
  }

  static int _hexNibble(int codeUnit) =>
      codeUnit <= 0x39 ? codeUnit - 0x30 : codeUnit - 0x57;
}
