import 'dart:io';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/repository/dart_git_backend.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/git_exception.dart';
import 'package:dart_git/src/repository/git_head.dart';
import 'package:dart_git/src/repository/git_object_parser.dart';
import 'package:dart_git/src/repository/native_git_backend.dart';

/// A Git repository with a selectable native-Git or pure-Dart object backend.
class GitRepository {
  new _(this.backend);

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

  /// Opens a repository at [directory] or searches its parent directories.
  ///
  /// Supports standard worktrees with a `.git` directory or `gitdir:` file,
  /// and bare repositories when [directory] is the repository itself.
  static Future<GitRepository> open(
    Directory directory, {
    GitBackendType backend = GitBackendType.dart,
  }) async {
    var candidate = directory.absolute;
    while (true) {
      if (await _hasRepositoryMarker(candidate)) {
        final instance = _createBackend(candidate, backend);
        if (await instance.isRepository) return GitRepository._(instance);
      }

      final parent = candidate.parent;
      if (parent.path == candidate.path) break;
      candidate = parent;
    }

    throw GitRepositoryNotFoundException(directory.path);
  }

  final GitBackend backend;

  /// Reads an object by ID, or returns `null` if it is absent.
  Future<GitStoredObject?> readObject(GitObjectId id) => backend.readObject(id);

  /// Reads and decodes an object, or returns `null` if it is absent.
  Future<GitObject?> readTypedObject(GitObjectId id) async {
    final stored = await readObject(id);
    return stored == null ? null : GitObjectParser.parse(stored);
  }

  /// Reads and decodes an object, throwing when it is absent.
  Future<GitObject> requireTypedObject(GitObjectId id) async {
    final stored = await requireObject(id);
    return GitObjectParser.parse(stored);
  }

  /// Reads an object by ID, throwing when it is absent.
  Future<GitStoredObject> requireObject(GitObjectId id) async {
    final object = await readObject(id);
    if (object == null) throw GitObjectNotFoundException(id);
    return object;
  }

  /// Writes an object to the repository.
  Future<GitObjectId> writeObject(GitObject object) =>
      backend.writeObject(object);

  /// Reads the last local config value for [key], or returns `null` if unset.
  Future<String?> getConfig(String key) => backend.getConfig(key);

  /// Sets a local config value, replacing any existing values for [key].
  Future<void> setConfig(String key, String value) =>
      backend.setConfig(key, value);

  /// Reads a direct ref, or returns `null` when it does not exist.
  Future<GitObjectId?> readRef(String name) => backend.readRef(name);

  /// Creates a direct ref only when it does not already exist.
  Future<void> createRef(String name, GitObjectId id) =>
      backend.createRef(name, id);

  /// Updates a direct ref, optionally checking its expected old value.
  Future<void> updateRef(
    String name,
    GitObjectId id, {
    GitObjectId? expectedOld,
  }) => backend.updateRef(name, id, expectedOld: expectedOld);

  /// Deletes a direct ref and returns `false` if it is absent.
  Future<bool> deleteRef(String name, {GitObjectId? expectedOld}) =>
      backend.deleteRef(name, expectedOld: expectedOld);

  /// Returns a ref's symbolic target, or `null` when it is direct/unset.
  Future<String?> readSymbolicRef(String name) => backend.readSymbolicRef(name);

  /// Resolves symbolic refs to an object ID, or returns `null` if unborn.
  Future<GitObjectId?> resolveRef(String name) => backend.resolveRef(name);

  /// Reads whether HEAD is attached to a ref or detached at an object.
  Future<GitHead> readHead() => backend.readHead();

  /// Sets a symbolic ref to another ref name.
  Future<void> setSymbolicRef(String name, String target) =>
      backend.setSymbolicRef(name, target);

  /// Points HEAD at a symbolic ref, including an unborn branch.
  Future<void> setHeadSymbolic(String target) =>
      backend.setSymbolicRef('HEAD', target);

  /// Detaches HEAD at an existing object.
  Future<void> setHeadDetached(GitObjectId id) => backend.setHeadDetached(id);

  static Future<bool> _hasRepositoryMarker(Directory directory) async {
    final gitEntry = '${directory.path}${Platform.pathSeparator}.git';
    if (Directory(gitEntry).existsSync() || File(gitEntry).existsSync()) {
      return true;
    }
    return File('${directory.path}${Platform.pathSeparator}HEAD')
            .existsSync() &&
        Directory('${directory.path}${Platform.pathSeparator}objects')
            .existsSync();
  }

  static GitBackend _createBackend(Directory directory, GitBackendType type) {
    return switch (type) {
      GitBackendType.dart => DartGitBackend(directory: directory),
      GitBackendType.native => NativeGitBackend(directory: directory),
    };
  }
}
