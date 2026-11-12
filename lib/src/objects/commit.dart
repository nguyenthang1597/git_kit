import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/core/git_signature.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

class GitCommit extends GitObject {
  new({
    required this.treeId,
    required this.author,
    required this.committer,
    required this.message,
    List<GitObjectId> parentIds = const [],
  }) : parentIds = List.unmodifiable(parentIds) {
    if (treeId.algorithm != GitHashAlgorithm.sha1) {
      throw ArgumentError('SHA-1 repository required for now');
    }

    if (this.parentIds.any((id) => id.algorithm != GitHashAlgorithm.sha1)) {
      throw ArgumentError('Parent object IDs must use SHA-1');
    }

    if (message.contains('\x00')) {
      throw ArgumentError('Commit message cannot contain NUL');
    }
  }

  final GitSignature author;
  final GitSignature committer;
  final String message;
  final List<GitObjectId> parentIds;
  final GitObjectId treeId;

  @override
  Uint8List encode() {
    final buffer = StringBuffer()..writeln('tree $treeId');

    for (final parent in parentIds) {
      buffer.writeln('parent $parent');
    }

    buffer
      ..writeln('author ${author.encode()}')
      ..writeln('committer ${committer.encode()}')
      ..writeln()
      ..write(message);

    return Uint8List.fromList(utf8.encode(buffer.toString()));
  }

  @override
  GitObjectType get type => GitObjectType.commit;
}
