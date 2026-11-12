import 'dart:io';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/core/git_signature.dart';
import 'package:dart_git/src/objects/commit.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/objects/tag.dart';
import 'package:dart_git/src/objects/tree.dart';
import 'package:dart_git/src/repository/dart_git_backend.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/git_exception.dart';
import 'package:dart_git/src/repository/git_head.dart';
import 'package:dart_git/src/repository/git_named_ref.dart';
import 'package:dart_git/src/repository/git_object_parser.dart';
import 'package:dart_git/src/repository/git_reference.dart';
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

  /// Writes [commit] after verifying its tree and parent commits exist.
  ///
  /// When [updateRef] is provided without [expectedOld], the ref is created
  /// only if it does not already exist. When [expectedOld] is provided, the
  /// existing ref is updated only if it still points to that ID. If
  /// [updateRef] is omitted, only the commit object is written.
  ///
  /// A ref-update conflict can leave the newly written commit unreachable,
  /// which is normal for Git's object database.
  Future<GitObjectId> createCommit(
    GitCommit commit, {
    String? updateRef,
    GitObjectId? expectedOld,
  }) async {
    if (updateRef == null && expectedOld != null) {
      throw ArgumentError('expectedOld requires updateRef.');
    }
    if (updateRef != null) GitReferenceName.validate(updateRef);
    if (expectedOld != null) requireSha1RefId(expectedOld);

    final tree = await requireTypedObject(commit.treeId);
    if (tree is! GitTree) {
      throw ArgumentError.value(
        commit.treeId,
        'commit.treeId',
        'A commit must reference a tree object.',
      );
    }
    for (final parentId in commit.parentIds) {
      final parent = await requireTypedObject(parentId);
      if (parent is! GitCommit) {
        throw ArgumentError.value(
          parentId,
          'commit.parentIds',
          'Commit parents must reference commit objects.',
        );
      }
    }

    final id = await writeObject(commit);
    if (updateRef != null) {
      if (expectedOld == null) {
        await backend.createRef(updateRef, id);
      } else {
        await backend.updateRef(updateRef, id, expectedOld: expectedOld);
      }
    }
    return id;
  }

  /// Reads the last local config value for [key], or returns `null` if unset.
  Future<String?> getConfig(String key) => backend.getConfig(key);

  /// Sets a local config value, replacing any existing values for [key].
  Future<void> setConfig(String key, String value) =>
      backend.setConfig(key, value);

  /// Lists local branches using short names such as `main` or `topic/feature`.
  Future<List<GitNamedRef>> listBranches() => _listNamedRefs('refs/heads/');

  /// Lists tags using short names. Annotated tag IDs refer to tag objects.
  Future<List<GitNamedRef>> listTags() => _listNamedRefs('refs/tags/');

  /// Creates a branch at [target], or at the current HEAD when omitted.
  ///
  /// The target must be an existing commit. Returns the target commit ID.
  Future<GitObjectId> createBranch(String name, {GitObjectId? target}) async {
    final reference = _namedRef('refs/heads/', name);
    final targetId = target ?? await resolveRef('HEAD');
    if (targetId == null) throw const GitReferenceNotFoundException('HEAD');
    final object = await requireTypedObject(targetId);
    if (object.type != GitObjectType.commit) {
      throw ArgumentError.value(
        targetId,
        'target',
        'A branch must target a commit.',
      );
    }
    await backend.createRef(reference, targetId);
    return targetId;
  }

  /// Deletes a branch, returning `false` if it does not exist.
  ///
  /// The branch currently checked out by HEAD cannot be deleted.
  Future<bool> deleteBranch(String name) async {
    final reference = _namedRef('refs/heads/', name);
    final head = await readHead();
    if (head.target == reference && await backend.readRef(reference) != null) {
      throw GitReferenceConflictException(
        reference,
        'Cannot delete the currently checked-out branch.',
      );
    }
    return await backend.deleteRef(reference);
  }

  /// Creates a lightweight tag, or an annotated tag when [tagger] and
  /// [message] are both supplied. Returns the ref's object ID.
  Future<GitObjectId> createTag(
    String name,
    GitObjectId target, {
    GitSignature? tagger,
    String? message,
  }) async {
    final reference = _namedRef('refs/tags/', name);
    if ((tagger == null) != (message == null)) {
      throw ArgumentError('An annotated tag requires both tagger and message.');
    }
    final targetObject = await requireTypedObject(target);
    if (await backend.readRef(reference) != null) {
      throw GitReferenceConflictException(
        reference,
        'The reference already exists.',
      );
    }

    final refId = tagger == null
        ? target
        : await writeObject(
            GitTag(
              objectId: target,
              objectType: targetObject.type,
              name: name,
              tagger: tagger,
              message: message!,
            ),
          );
    await backend.createRef(reference, refId);
    return refId;
  }

  /// Deletes a tag, returning `false` if it does not exist.
  Future<bool> deleteTag(String name) =>
      backend.deleteRef(_namedRef('refs/tags/', name));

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

  Future<List<GitNamedRef>> _listNamedRefs(String prefix) async {
    final refs = await backend.listRefs(prefix);
    return refs
        .map(
          (ref) =>
              GitNamedRef(name: ref.name.substring(prefix.length), id: ref.id),
        )
        .toList(growable: false);
  }

  static String _namedRef(String prefix, String name) {
    final reference = '$prefix$name';
    GitReferenceName.validate(reference);
    return reference;
  }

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
