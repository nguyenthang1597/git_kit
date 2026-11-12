import 'dart:convert';

import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/core/git_signature.dart';
import 'package:dart_git/src/objects/blob.dart';
import 'package:dart_git/src/objects/commit.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/objects/tag.dart';
import 'package:dart_git/src/objects/tree.dart';
import 'package:dart_git/src/objects/tree_entry.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/git_exception.dart';

/// Decodes loose object content into the library's typed Git object models.
class GitObjectParser {
  static GitObject parse(GitStoredObject stored) {
    if (stored.id.algorithm != GitHashAlgorithm.sha1) {
      throw const UnsupportedGitFormatException(
        'Only SHA-1 Git objects are currently supported.',
      );
    }
    _verifyStoredId(stored);

    final object = switch (stored.type) {
      GitObjectType.blob => GitBlob(stored.content),
      GitObjectType.tree => _parseTree(stored),
      GitObjectType.commit => _parseCommit(stored),
      GitObjectType.tag => _parseTag(stored),
    };
    if (!_sameBytes(object.encode(), stored.content)) {
      throw GitObjectFormatException(
        'The ${stored.type.name} object cannot be represented without '
        'data loss.',
        objectId: stored.id,
      );
    }
    return object;
  }

  static GitTree _parseTree(GitStoredObject stored) {
    final entries = <GitTreeEntry>[];
    final names = <String>{};
    var offset = 0;
    while (offset < stored.content.length) {
      final modeEnd = _indexOf(stored.content, 32, offset);
      if (modeEnd < 0) {
        throw _malformed(stored, 'Tree entry is missing its mode separator.');
      }
      final nameStart = modeEnd + 1;
      final nameEnd = _indexOf(stored.content, 0, nameStart);
      if (nameEnd < 0) {
        throw _malformed(stored, 'Tree entry name is not NUL-terminated.');
      }
      final objectIdStart = nameEnd + 1;
      final objectIdEnd = objectIdStart + 20;
      if (objectIdEnd > stored.content.length) {
        throw _malformed(stored, 'Tree entry has a truncated object ID.');
      }

      final modeBytes = stored.content.sublist(offset, modeEnd);
      if (modeBytes.any((byte) => byte < 48 || byte > 57)) {
        throw _malformed(stored, 'Tree entry mode is not numeric.');
      }
      final modeText = ascii.decode(modeBytes);
      final name = _decodeUtf8(
        stored.content.sublist(nameStart, nameEnd),
        stored,
        'Tree entry name is not valid UTF-8.',
      );
      if (name.isEmpty ||
          name == '.' ||
          name == '..' ||
          name.contains('/') ||
          name.contains('\n') ||
          !names.add(name)) {
        throw _malformed(stored, 'Invalid or duplicate tree entry name.');
      }
      final mode = _parseMode(modeText, stored);
      final objectId = GitObjectId.parse(
        _toHex(stored.content.sublist(objectIdStart, objectIdEnd)),
      );
      entries.add(GitTreeEntry(name: name, mode: mode, objectId: objectId));
      offset = objectIdEnd;
    }

    return GitTree(entries: entries);
  }

  static GitCommit _parseCommit(GitStoredObject stored) {
    final text = _decodeUtf8(
      stored.content,
      stored,
      'Commit is not valid UTF-8.',
    );
    final separator = text.indexOf('\n\n');
    if (separator < 0) {
      throw _malformed(
        stored,
        'Commit is missing the header/message separator.',
      );
    }

    GitObjectId? treeId;
    GitSignature? author;
    GitSignature? committer;
    final parentIds = <GitObjectId>[];
    final headers = text.substring(0, separator).split('\n');
    for (final line in headers) {
      if (line.startsWith(' ')) {
        throw const UnsupportedGitFormatException(
          'Multiline commit headers are not supported by the typed model.',
        );
      }
      final splitAt = line.indexOf(' ');
      if (splitAt <= 0) {
        throw _malformed(stored, 'Invalid commit header: $line');
      }
      final key = line.substring(0, splitAt);
      final value = line.substring(splitAt + 1);
      switch (key) {
        case 'tree':
          if (treeId != null) {
            throw _malformed(stored, 'Commit has more than one tree header.');
          }
          treeId = _parseObjectId(value, stored);
        case 'parent':
          parentIds.add(_parseObjectId(value, stored));
        case 'author':
          if (author != null) {
            throw _malformed(stored, 'Commit has more than one author header.');
          }
          author = _parseSignature(value, stored, 'author');
        case 'committer':
          if (committer != null) {
            throw _malformed(
              stored,
              'Commit has more than one committer header.',
            );
          }
          committer = _parseSignature(value, stored, 'committer');
        default:
          throw UnsupportedGitFormatException(
            'Commit header "$key" is not supported by the typed model.',
          );
      }
    }

    if (treeId == null || author == null || committer == null) {
      throw _malformed(stored, 'Commit is missing a required header.');
    }

    final message = text.substring(separator + 2);
    if (message.contains('\x00')) {
      throw _malformed(stored, 'Commit message contains NUL.');
    }
    return GitCommit(
      treeId: treeId,
      parentIds: parentIds,
      author: author,
      committer: committer,
      message: message,
    );
  }

  static GitTag _parseTag(GitStoredObject stored) {
    final text = _decodeUtf8(stored.content, stored, 'Tag is not valid UTF-8.');
    final separator = text.indexOf('\n\n');
    if (separator < 0) {
      throw _malformed(stored, 'Tag is missing the header/message separator.');
    }

    GitObjectId? objectId;
    GitObjectType? objectType;
    String? name;
    GitSignature? tagger;
    for (final line in text.substring(0, separator).split('\n')) {
      final splitAt = line.indexOf(' ');
      if (splitAt <= 0) throw _malformed(stored, 'Invalid tag header: $line');
      final key = line.substring(0, splitAt);
      final value = line.substring(splitAt + 1);
      switch (key) {
        case 'object':
          if (objectId != null) {
            throw _malformed(stored, 'Tag has more than one object header.');
          }
          objectId = _parseObjectId(value, stored);
        case 'type':
          if (objectType != null) {
            throw _malformed(stored, 'Tag has more than one type header.');
          }
          objectType = _parseObjectType(value, stored);
        case 'tag':
          if (name != null) {
            throw _malformed(stored, 'Tag has more than one name header.');
          }
          name = value;
        case 'tagger':
          if (tagger != null) {
            throw _malformed(stored, 'Tag has more than one tagger header.');
          }
          tagger = _parseSignature(value, stored, 'tagger');
        default:
          throw UnsupportedGitFormatException(
            'Tag header "$key" is not supported by the typed model.',
          );
      }
    }

    if (objectId == null || objectType == null || name == null) {
      throw _malformed(stored, 'Tag is missing a required header.');
    }
    if (tagger == null) {
      throw const UnsupportedGitFormatException(
        'Tag objects without a tagger are not supported by the typed model.',
      );
    }
    if (name.isEmpty || name.contains('\n') || name.contains('\r')) {
      throw _malformed(stored, 'Invalid tag name.');
    }
    final message = text.substring(separator + 2);
    if (message.contains('\x00')) {
      throw _malformed(stored, 'Tag message contains NUL.');
    }

    return GitTag(
      objectId: objectId,
      objectType: objectType,
      name: name,
      tagger: tagger,
      message: message,
    );
  }

  static GitObjectId _parseObjectId(String value, GitStoredObject stored) {
    try {
      return GitObjectId.parse(value);
    } on FormatException catch (error) {
      throw GitObjectFormatException(
        'Invalid object ID in ${stored.type.name} ${stored.id}.',
        cause: error,
        objectId: stored.id,
      );
    }
  }

  static GitObjectType _parseObjectType(String value, GitStoredObject stored) {
    for (final type in GitObjectType.values) {
      if (type.name == value) return type;
    }
    throw GitObjectFormatException(
      'Invalid target type "$value" in tag ${stored.id}.',
      objectId: stored.id,
    );
  }

  static GitSignature _parseSignature(
    String value,
    GitStoredObject stored,
    String header,
  ) {
    final match = RegExp(r'^(.+) <([^<>]+)> (-?[0-9]+) ([+-][0-9]{4})$')
        .firstMatch(value);
    if (match == null) {
      throw _malformed(stored, 'Invalid $header signature.');
    }

    final seconds = int.tryParse(match.group(3)!);
    if (seconds == null) {
      throw _malformed(stored, 'Invalid timestamp in $header signature.');
    }
    final name = match.group(1)!;
    final email = match.group(2)!;
    final timezone = match.group(4)!;
    if (name.contains('\n') ||
        name.contains('\r') ||
        email.contains('<') ||
        email.contains('>') ||
        !RegExp(r'^[+-](?:[01][0-9]|2[0-3])[0-5][0-9]$').hasMatch(timezone) ||
        seconds < -8640000000000 ||
        seconds > 8640000000000) {
      throw _malformed(stored, 'Invalid $header signature.');
    }

    return GitSignature(
      name: name,
      email: email,
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        seconds * 1000,
        isUtc: true,
      ),
      timezone: timezone,
    );
  }

  static GitFileMode _parseMode(String value, GitStoredObject stored) {
    try {
      return GitFileMode.fromValue(value);
    } on FormatException catch (error) {
      throw GitObjectFormatException(
        'Invalid tree entry mode "$value" in ${stored.id}.',
        cause: error,
        objectId: stored.id,
      );
    }
  }

  static String _decodeUtf8(
    List<int> bytes,
    GitStoredObject stored,
    String message,
  ) {
    try {
      return utf8.decode(bytes);
    } on FormatException catch (error) {
      throw GitObjectFormatException(
        message,
        cause: error,
        objectId: stored.id,
      );
    }
  }

  static void _verifyStoredId(GitStoredObject stored) {
    final header = ascii.encode(
      '${stored.type.name} ${stored.content.length}\x00',
    );
    final serialized = [...header, ...stored.content];
    if (GitObjectId.hash(serialized) != stored.id) {
      throw GitObjectFormatException(
        'Stored object contents do not match ID ${stored.id}.',
        objectId: stored.id,
      );
    }
  }

  static GitObjectFormatException _malformed(
    GitStoredObject stored,
    String message,
  ) => GitObjectFormatException(message, objectId: stored.id);

  static int _indexOf(List<int> bytes, int value, int start) {
    for (var index = start; index < bytes.length; index++) {
      if (bytes[index] == value) return index;
    }
    return -1;
  }

  static String _toHex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  static bool _sameBytes(List<int> first, List<int> second) {
    if (first.length != second.length) return false;
    for (var index = 0; index < first.length; index++) {
      if (first[index] != second[index]) return false;
    }
    return true;
  }
}
