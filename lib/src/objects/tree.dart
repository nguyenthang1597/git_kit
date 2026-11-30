import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/objects/tree_entry.dart';

class GitTree extends GitObject {
  new({required List<GitTreeEntry> entries})
    : entries = List.unmodifiable(entries) {
    _validateEntries(this.entries);
  }

  final List<GitTreeEntry> entries;

  @override
  Iterable<GitObjectId> get referencedObjectIds =>
      entries.map((entry) => entry.objectId);

  @override
  Uint8List encode() {
    final sorted = [...entries]..sort(_compareEntries);

    final builder = BytesBuilder(copy: false);

    for (final entry in sorted) {
      builder
        ..add(ascii.encode('${entry.mode.value} '))
        ..add(utf8.encode(entry.name))
        ..add([0])
        ..add(entry.objectId.toBytes());
    }

    return builder.takeBytes();
  }

  @override
  GitObjectType get type => GitObjectType.tree;

  static void _validateEntries(List<GitTreeEntry> entries) {
    final names = <String>{};

    for (final entry in entries) {
      if (entry.name.isEmpty ||
          entry.name == '.' ||
          entry.name == '..' ||
          entry.name.contains('/') ||
          entry.name.contains('\x00') ||
          entry.name.contains('\n')) {
        throw ArgumentError.value(
          entry.name,
          'name',
          'Invalid tree entry name',
        );
      }

      if (!names.add(entry.name)) {
        throw ArgumentError.value(
          entry.name,
          'entries',
          'Duplicate tree entry name',
        );
      }
    }
  }

  static int _compareEntries(GitTreeEntry a, GitTreeEntry b) {
    final aBytes = utf8.encode(a.isDirectory ? '${a.name}/' : a.name);

    final bBytes = utf8.encode(b.isDirectory ? '${b.name}/' : b.name);

    final length = aBytes.length < bBytes.length
        ? aBytes.length
        : bBytes.length;

    for (var i = 0; i < length; i++) {
      final comparison = aBytes[i].compareTo(bBytes[i]);

      if (comparison != 0) {
        return comparison;
      }
    }

    return aBytes.length.compareTo(bBytes.length);
  }
}
