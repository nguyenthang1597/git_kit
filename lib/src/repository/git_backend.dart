import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:git_kit/src/core/git_object_id.dart';
import 'package:git_kit/src/index/git_index.dart';
import 'package:git_kit/src/objects/git_object.dart';
import 'package:git_kit/src/objects/git_object_type.dart';
import 'package:git_kit/src/repository/git_head.dart';
import 'package:git_kit/src/repository/git_named_ref.dart';
import 'package:git_kit/src/repository/git_remote.dart';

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
  ///
  /// When [initialBranch] is provided, `HEAD` is initialized to
  /// `refs/heads/<initialBranch>`.
  Future<void> initialize({
    GitHashAlgorithm hashAlgorithm = GitHashAlgorithm.sha1,
    String? initialBranch,
  });

  /// Returns the repository's configured object hash algorithm.
  Future<GitHashAlgorithm> get hashAlgorithm;

  /// Returns whether the configured directory contains a Git repository.
  Future<bool> get isRepository;

  /// Reads the repository index, returning an empty index if it is absent.
  Future<GitIndex> readIndex();

  /// Atomically writes [index] to the repository index file.
  Future<void> writeIndex(GitIndex index);

  /// Reads an object, or returns `null` when the object does not exist.
  Future<GitStoredObject?> readObject(GitObjectId id);

  /// Reads the last local value for [key], or returns `null` when unset.
  Future<String?> getConfig(String key);

  /// Sets [key] in the repository's local configuration.
  Future<void> setConfig(String key, String value);

  /// Lists configured remotes from the repository's local configuration,
  /// sorted by remote name.
  Future<List<GitRemote>> listRemotes();

  /// Returns the configured remote named [name], or `null` if absent.
  Future<GitRemote?> getRemote(String name);

  /// Adds a remote named [name] pointing to [url].
  ///
  /// When [fetchRefspecs] is omitted, Git's default refspec
  /// `+refs/heads/*:refs/remotes/<name>/*` is configured.
  Future<GitRemote> addRemote(
    String name,
    String url, {
    String? pushUrl,
    List<String>? fetchRefspecs,
  });

  /// Updates the primary URL of an existing remote.
  Future<GitRemote> setRemoteUrl(String name, String url);

  /// Sets or clears (`null`) the push URL override of an existing remote.
  Future<GitRemote> setRemotePushUrl(String name, String? pushUrl);

  /// Removes a remote configuration and its remote-tracking refs, returning
  /// `false` if the remote was not configured.
  Future<bool> removeRemote(String name);

  /// Fetches objects and refs from [remote] (a configured remote name or URL).
  Future<void> fetch({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool prune = false,
    bool tags = false,
  });

  /// Pushes refs to [remote] (a configured remote name or URL).
  Future<void> push({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool force = false,
    bool tags = false,
    bool delete = false,
  });

  /// Lists direct refs under [prefix], returning fully qualified ref names.
  Future<List<GitNamedRef>> listRefs(String prefix);

  /// Reads a direct ref, or returns `null` when it does not exist.
  Future<GitObjectId?> readRef(String name);

  /// Creates a ref only when it does not already exist.
  Future<void> createRef(String name, GitObjectId id);

  /// Updates an existing ref, optionally checking its current value.
  Future<void> updateRef(
    String name,
    GitObjectId id, {
    GitObjectId? expectedOld,
  });

  /// Deletes an existing ref; returns `false` when it is absent.
  Future<bool> deleteRef(String name, {GitObjectId? expectedOld});

  /// Returns a ref's symbolic target, or `null` if it is direct/unset.
  Future<String?> readSymbolicRef(String name);

  /// Resolves direct and symbolic refs, returning `null` when unresolved.
  Future<GitObjectId?> resolveRef(String name);

  /// Reads the current symbolic or detached HEAD state.
  Future<GitHead> readHead();

  /// Sets a symbolic ref to another ref name.
  Future<void> setSymbolicRef(String name, String target);

  /// Sets HEAD to an object ID, detaching it from a branch.
  Future<void> setHeadDetached(GitObjectId id);

  /// Writes [object] and returns its object ID.
  Future<GitObjectId> writeObject(GitObject object);

  /// Reads blob content as a stream. The returned stream throws when [id] is
  /// missing or does not identify a blob.
  Stream<List<int>> readBlobStream(GitObjectId id);

  /// Writes a blob from [content], verifying it contains exactly [size] bytes.
  Future<GitObjectId> writeBlobStream(
    Stream<List<int>> content, {
    required int size,
  });

  /// Creates a linked worktree at [path].
  ///
  /// When [createBranch] is `true`, [branch] is required and a new branch is
  /// created at [commitId] (or HEAD if omitted). When [createBranch] is `false`
  /// and [branch] is supplied, that existing branch is checked out. When
  /// [branch] is omitted, the worktree is created with a detached HEAD at
  /// [commitId] (or HEAD if omitted).
  Future<void> addWorktree(
    Directory path, {
    String? branch,
    GitObjectId? commitId,
    bool createBranch = false,
  });

  /// Removes a linked worktree at [path].
  ///
  /// Set [force] to remove a worktree with uncommitted local modifications.
  Future<void> removeWorktree(Directory path, {bool force = false});

  /// Re-packs objects using the backend's supported object database tooling.
  Future<void> repack();

  /// Runs garbage collection using the backend's supported object database
  /// tooling.
  Future<void> garbageCollect();
}
