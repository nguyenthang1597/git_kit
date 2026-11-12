import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

class GitBlob extends GitObject {
  new(List<int> content) : content = Uint8List.fromList(content);

  new text(String text) : content = Uint8List.fromList(utf8.encode(text));

  final Uint8List content;

  @override
  Uint8List encode() => Uint8List.fromList(content);

  @override
  GitObjectType get type => GitObjectType.blob;

  String get text => utf8.decode(content);
}
