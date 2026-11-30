import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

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

    return Uint8List.fromList([...header, ...content]);
  }

  /// The SHA-1 object ID, retained as the default for compatibility.
  GitObjectId get id => idFor(GitHashAlgorithm.sha1);

  /// Returns this object's ID for the requested repository hash algorithm.
  GitObjectId idFor(GitHashAlgorithm algorithm) =>
      GitObjectId.hash(serialize(), algorithm: algorithm);
}
