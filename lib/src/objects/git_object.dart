import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

abstract class GitObject {
  const new();

  GitObjectType get type;

  Uint8List encode();

  Uint8List serialize() {
    final content = encode();
    final header = ascii.encode('${type.name} ${content.length}\x00');

    return Uint8List.fromList([...header, ...content]);
  }

  GitObjectId get id => GitObjectId.hash(serialize());
}
