import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/repository/git_io_utils.dart';

abstract class GitObject {
  const new();

  GitObjectType get type;

  Uint8List encode();

  Iterable<GitObjectId> get referencedObjectIds => const [];

  void validateHashAlgorithm(GitHashAlgorithm algorithm) {
    if (referencedObjectIds.any((id) => id.algorithm != algorithm)) {
      throw ArgumentError(
        'Referenced object IDs must use ${algorithm.gitName}.',
      );
    }
  }

  Uint8List serialize() {
    final content = encode();
    final header = ascii.encode('${type.name} ${content.length}\x00');
    final result = Uint8List(header.length + content.length)
      ..setRange(0, header.length, header)
      ..setRange(header.length, header.length + content.length, content);
    return result;
  }

  /// The SHA-1 object ID, retained as the default for compatibility.
  GitObjectId get id => idFor(GitHashAlgorithm.sha1);

  /// Returns this object's ID for the requested repository hash algorithm.
  GitObjectId idFor(GitHashAlgorithm algorithm) =>
      hashGitObjectContent(type, encode(), algorithm: algorithm);
}
