import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/repository/git_backend.dart';

/// Git loose-object storage implemented with Dart's filesystem and zlib APIs.
class DartGitBackend implements GitBackend {
  DartGitBackend({required this.directory});

  final Directory directory;

  Directory get _gitDirectory => Directory('${directory.path}/.git');
  Directory get _objectsDirectory => Directory('${_gitDirectory.path}/objects');

  @override
  Future<void> initialize() async {
    await _objectsDirectory.create(recursive: true);
    await Directory('${_gitDirectory.path}/refs/heads').create(recursive: true);
    await Directory('${_gitDirectory.path}/refs/tags').create(recursive: true);
    final headFile = File('${_gitDirectory.path}/HEAD');
    if (!await headFile.exists()) {
      await headFile.writeAsString('ref: refs/heads/main\n', flush: true);
    }
    final configFile = File('${_gitDirectory.path}/config');
    if (!await configFile.exists()) {
      await configFile.writeAsString(
        '[core]\n'
        '\trepositoryformatversion = 0\n'
        '\tfilemode = true\n'
        '\tbare = false\n'
        '\tlogallrefupdates = true\n',
        flush: true,
      );
    }
  }

  @override
  Future<bool> get isRepository async =>
      await File('${_gitDirectory.path}/HEAD').exists() &&
      await _objectsDirectory.exists();

  @override
  Future<GitStoredObject?> readObject(GitObjectId id) async {
    _requireSha1(id);
    final file = File(
      '${_objectsDirectory.path}/${id.hex.substring(0, 2)}/'
      '${id.hex.substring(2)}',
    );
    if (!await file.exists()) return null;

    final serialized = Uint8List.fromList(
      ZLibDecoder().convert(await file.readAsBytes()),
    );
    final separator = serialized.indexOf(0);
    if (separator < 0) {
      throw FormatException('Invalid loose object header for $id');
    }

    final header = ascii.decode(serialized.sublist(0, separator));
    final match = RegExp(r'^(blob|tree|commit|tag) ([0-9]+)$')
        .firstMatch(header);
    if (match == null) {
      throw FormatException('Invalid loose object header for $id');
    }
    final type = _parseType(match.group(1)!);
    final content = serialized.sublist(separator + 1);
    if (content.length != int.parse(match.group(2)!)) {
      throw FormatException('Invalid loose object size for $id');
    }
    if (GitObjectId.hash(serialized) != id) {
      throw FormatException('Loose object hash does not match $id');
    }

    return GitStoredObject(id: id, type: type, content: content);
  }

  @override
  Future<GitObjectId> writeObject(GitObject object) async {
    final serialized = object.serialize();
    final id = GitObjectId.hash(serialized);
    final file = File(
      '${_objectsDirectory.path}/${id.hex.substring(0, 2)}/'
      '${id.hex.substring(2)}',
    );
    await file.parent.create(recursive: true);
    if (await file.exists()) return id;

    final temporary = File(
      '${file.path}.tmp-${pid}-'
      '${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await temporary.writeAsBytes(ZLibEncoder().convert(serialized));
      await temporary.rename(file.path);
    } on FileSystemException {
      // A concurrent writer may have installed the same content-addressed file.
      if (!await file.exists()) rethrow;
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
    return id;
  }

  static GitObjectType _parseType(String value) =>
      GitObjectType.values.firstWhere((type) => type.name == value);

  static void _requireSha1(GitObjectId id) {
    if (id.algorithm != GitHashAlgorithm.sha1) {
      throw ArgumentError('Only SHA-1 repositories are currently supported');
    }
  }
}
