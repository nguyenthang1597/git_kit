import 'dart:io';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/repository/dart_git_backend.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/native_git_backend.dart';

/// A Git repository with a selectable native-Git or pure-Dart object backend.
class GitRepository {
  GitRepository._(this.backend);

  /// Initializes a repository at [directory].
  ///
  /// The pure-Dart backend is the default and does not require the Git
  /// executable. Choose [GitBackendType.native] to delegate object operations
  /// to an installed Git executable.
  static Future<GitRepository> init(
    Directory directory, {
    GitBackendType backend = GitBackendType.dart,
  }) async {
    final instance = _createBackend(directory, backend);
    await instance.initialize();
    return GitRepository._(instance);
  }

  /// Opens an existing repository at [directory].
  static Future<GitRepository> open(
    Directory directory, {
    GitBackendType backend = GitBackendType.dart,
  }) async {
    final instance = _createBackend(directory, backend);
    if (!await instance.isRepository) {
      throw ArgumentError.value(
        directory.path,
        'directory',
        'Not a Git repository',
      );
    }
    return GitRepository._(instance);
  }

  final GitBackend backend;

  /// Reads an object by ID, or returns `null` if it is absent.
  Future<GitStoredObject?> readObject(GitObjectId id) => backend.readObject(id);

  /// Writes an object to the repository.
  Future<GitObjectId> writeObject(GitObject object) =>
      backend.writeObject(object);

  static GitBackend _createBackend(Directory directory, GitBackendType type) {
    return switch (type) {
      GitBackendType.dart => DartGitBackend(directory: directory),
      GitBackendType.native => NativeGitBackend(directory: directory),
    };
  }
}
