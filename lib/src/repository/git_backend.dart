import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';

/// Selects whether repository operations are performed by Git or Dart.
enum GitBackendType { dart, native }

/// The uncompressed content of a Git object, without its `<type> <size>\0` header.
class GitStoredObject {
  new({required this.id, required this.type, required List<int> content})
    : content = Uint8List.fromList(content);

  final Uint8List content;
  final GitObjectId id;
  final GitObjectType type;
}

/// Storage operations implemented by the native and pure-Dart backends.
abstract interface class GitBackend {
  /// Initializes the repository at the configured directory.
  Future<void> initialize();

  /// Returns whether the configured directory contains a Git repository.
  Future<bool> get isRepository;

  /// Reads an object, or returns `null` when the object does not exist.
  Future<GitStoredObject?> readObject(GitObjectId id);

  /// Reads the last local value for [key], or returns `null` when unset.
  Future<String?> getConfig(String key);

  /// Sets [key] in the repository's local configuration.
  Future<void> setConfig(String key, String value);

  /// Writes [object] and returns its object ID.
  Future<GitObjectId> writeObject(GitObject object);
}
