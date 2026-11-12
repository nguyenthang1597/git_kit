import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/core/git_signature.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

class GitTag extends GitObject {
  new({
    required this.objectId,
    required this.objectType,
    required this.name,
    required this.tagger,
    required this.message,
  }) {
    if (objectId.algorithm != GitHashAlgorithm.sha1) {
      throw ArgumentError('SHA-1 repository required for now');
    }

    if (name.isEmpty || name.contains('\n') || name.contains('\r')) {
      throw ArgumentError.value(name, 'name');
    }

    if (message.contains('\x00')) {
      throw ArgumentError('Tag message cannot contain NUL');
    }
  }

  final String message;
  final String name;
  final GitObjectId objectId;
  final GitObjectType objectType;
  final GitSignature tagger;

  @override
  Uint8List encode() {
    final buffer = StringBuffer()
      ..writeln('object $objectId')
      ..writeln('type ${objectType.name}')
      ..writeln('tag $name')
      ..writeln('tagger ${tagger.encode()}')
      ..writeln()
      ..write(message);

    return Uint8List.fromList(utf8.encode(buffer.toString()));
  }

  @override
  GitObjectType get type => GitObjectType.tag;
}
