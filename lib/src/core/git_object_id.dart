import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

enum GitHashAlgorithm { sha1, sha256 }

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
    final expectedLength = switch (algorithm) {
      GitHashAlgorithm.sha1 => 40,
      GitHashAlgorithm.sha256 => 64,
    };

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
    return List.generate(
      byteLength,
      (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16),
    );
  }
}
