import 'dart:convert';
import 'dart:io';

import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/core/git_signature.dart';
import 'package:dart_git/src/index/git_index.dart';
import 'package:dart_git/src/index/git_index_entry.dart';
import 'package:dart_git/src/objects/blob.dart';
import 'package:dart_git/src/objects/commit.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/objects/tag.dart';
import 'package:dart_git/src/objects/tree.dart';
import 'package:dart_git/src/objects/tree_entry.dart';
import 'package:dart_git/src/repository/dart_git_backend.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/git_diff.dart';
import 'package:dart_git/src/repository/git_exception.dart';
import 'package:dart_git/src/repository/git_head.dart';
import 'package:dart_git/src/repository/git_merge.dart';
import 'package:dart_git/src/repository/git_named_ref.dart';
import 'package:dart_git/src/repository/git_object_parser.dart';
import 'package:dart_git/src/repository/git_reference.dart';
import 'package:dart_git/src/repository/git_remote.dart';
import 'package:dart_git/src/repository/git_remote_config.dart';
import 'package:dart_git/src/repository/git_status.dart';
import 'package:dart_git/src/repository/native_git_backend.dart';

/// A Git repository with a selectable native-Git or pure-Dart object backend.
class GitRepository {
  new _(this.backend, this.directory);

  /// Initializes a repository at [directory].
  ///
  /// The pure-Dart backend is the default and does not require the Git
  /// executable. Choose [GitBackendType.native] to delegate object operations
  /// to an installed Git executable.
  static Future<GitRepository> init(
    Directory directory, {
    GitBackendType backend = GitBackendType.dart,
    GitHashAlgorithm hashAlgorithm = GitHashAlgorithm.sha1,
  }) async {
    final instance = _createBackend(directory, backend);
    await instance.initialize(hashAlgorithm: hashAlgorithm);
    return GitRepository._(instance, directory.absolute);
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
        if (await instance.isRepository) {
          return GitRepository._(instance, candidate);
        }
      }

      final parent = candidate.parent;
      if (parent.path == candidate.path) break;
      candidate = parent;
    }

    throw GitRepositoryNotFoundException(directory.path);
  }

  final GitBackend backend;
  final Directory directory;

  /// Returns the repository's configured object hash algorithm.
  Future<GitHashAlgorithm> get hashAlgorithm => backend.hashAlgorithm;

  /// Reads the repository's index, returning an empty index if it is absent.
  Future<GitIndex> readIndex() => backend.readIndex();

  /// Atomically writes [index] to the repository's index file.
  Future<void> writeIndex(GitIndex index) => backend.writeIndex(index);

  /// Stages a working-tree file or directory into the index.
  ///
  /// A missing path stages its deletion. Directory staging recurses without
  /// following symbolic links. Paths are relative to the worktree root.
  Future<void> stage(String path) async {
    await _requireWorktree();
    final relativePath = _normalizeWorktreePath(path);
    _checkNoSymlinkParents(relativePath);
    final index = await readIndex();
    final existingEntries = {
      for (final entry in index.entries)
        if (entry.stage == 0) entry.path: entry,
    };
    final trackedPaths = <String>{
      ...index.entries.map((entry) => entry.path),
      ...(await _allHeadIndexEntries()).map((entry) => entry.path),
    };
    final absolutePath = _absoluteWorktreePath(relativePath);
    final type = FileSystemEntity.typeSync(absolutePath, followLinks: false);
    final ignoreRules = await _loadIgnoreRules(
      relativePath: relativePath,
      includeTargetDirectory: type == FileSystemEntityType.directory,
    );
    final stagedEntries = <String, GitIndexEntry>{};
    final fileModeEnabled = await _fileModeEnabled();
    if (type == FileSystemEntityType.directory) {
      await _collectStagedFiles(
        absolutePath,
        relativePath,
        existingEntries,
        stagedEntries,
        fileModeEnabled,
        ignoreRules,
        trackedPaths,
      );
    } else if (type == FileSystemEntityType.file ||
        type == FileSystemEntityType.link) {
      if (!_isIgnored(relativePath, false, ignoreRules) ||
          trackedPaths.contains(relativePath)) {
        stagedEntries[relativePath] = await _stageFile(
          absolutePath,
          relativePath,
          type,
          existingEntries[relativePath],
          fileModeEnabled,
        );
      }
    } else if (type != FileSystemEntityType.notFound) {
      throw UnsupportedGitFormatException(
        'Cannot stage $path: unsupported filesystem entry type.',
      );
    }

    final updatedEntries = index.entries.where((entry) {
      return entry.path != relativePath &&
          !entry.path.startsWith('$relativePath/');
    }).toList()..addAll(stagedEntries.values);
    await writeIndex(
      GitIndex(
        version: index.version,
        hashAlgorithm: index.hashAlgorithm,
        entries: updatedEntries,
      ),
    );
  }

  /// Compares HEAD, the index, and the worktree without modifying the repo.
  ///
  /// Reports staged and unstaged changes separately, omitting ignored
  /// untracked files.
  Future<GitStatus> status() async {
    await _requireWorktree();
    final index = await readIndex();
    final headEntries = {
      for (final entry in await _allHeadIndexEntries()) entry.path: entry,
    };
    final indexedEntries = <String, GitIndexEntry>{};
    final conflictedPaths = <String>{};
    for (final entry in index.entries) {
      if (entry.stage == 0) {
        indexedEntries[entry.path] = entry;
      } else {
        conflictedPaths.add(entry.path);
      }
    }
    final trackedPaths = <String>{...headEntries.keys, ...indexedEntries.keys};
    final ignoreRules = await _loadIgnoreRules();
    final fileModeEnabled = await _fileModeEnabled();
    final hashAlgorithm = await backend.hashAlgorithm;
    final worktreeEntries = <String, _WorkingTreeEntry>{};
    await _collectWorktreeEntries(
      directory.path,
      '',
      indexedEntries,
      worktreeEntries,
      fileModeEnabled,
      ignoreRules,
      trackedPaths,
      hashAlgorithm,
    );

    final paths = <String>{
      ...headEntries.keys,
      ...indexedEntries.keys,
      ...worktreeEntries.keys,
      ...conflictedPaths,
    };
    final stagedChanges = <String, GitStatusChange>{};
    for (final path in paths) {
      if (conflictedPaths.contains(path)) {
        stagedChanges[path] = GitStatusChange.conflicted;
        continue;
      }
      final change = _compareIndexToHead(
        headEntries[path],
        indexedEntries[path],
      );
      if (change != null) stagedChanges[path] = change;
    }
    final renamedFrom = _detectStagedRenames(
      stagedChanges,
      headEntries,
      indexedEntries,
    );

    final statusEntries = <GitStatusEntry>[];
    for (final path in paths) {
      final staged = stagedChanges[path];
      final unstaged = conflictedPaths.contains(path)
          ? null
          : _compareWorktreeToIndex(
              path,
              headEntries,
              indexedEntries,
              worktreeEntries,
            );
      if (staged == null && unstaged == null) continue;
      statusEntries.add(
        GitStatusEntry(
          path: path,
          staged: staged,
          unstaged: unstaged,
          oldPath: renamedFrom[path],
        ),
      );
    }
    statusEntries.sort((left, right) => left.path.compareTo(right.path));
    return GitStatus(entries: statusEntries);
  }

  /// Diffs the trees of two commits by their file modes and blob IDs.
  ///
  /// Binary detection uses the Git-compatible NUL-byte heuristic. The result
  /// is a file-level diff; call [GitDiff.toPatch] for a basic text patch.
  Future<GitDiff> diffCommits(
    GitObjectId oldCommitId,
    GitObjectId newCommitId,
  ) async {
    final oldCommit = await requireCommit(oldCommitId);
    final newCommit = await requireCommit(newCommitId);
    return await diffTrees(oldCommit.treeId, newCommit.treeId);
  }

  /// Diffs two tree objects by their file modes and blob IDs.
  Future<GitDiff> diffTrees(
    GitObjectId oldTreeId,
    GitObjectId newTreeId,
  ) async {
    await requireTree(oldTreeId);
    await requireTree(newTreeId);
    final oldEntries = await _flattenTree(oldTreeId, '');
    final newEntries = await _flattenTree(newTreeId, '');
    return await _diffEntryMaps(_entryMap(oldEntries), _entryMap(newEntries));
  }

  /// Diffs the index against [baseCommitId], or against HEAD by default.
  ///
  /// An unborn HEAD is treated as an empty tree. Indexes with unresolved
  /// conflicts cannot be represented as a single snapshot and are rejected.
  Future<GitDiff> diffIndex({GitObjectId? baseCommitId}) async {
    final index = await readIndex();
    _requireResolvedIndex(index);
    final baseId = baseCommitId ?? (await readHead()).objectId;
    final baseEntries = baseId == null
        ? <String, GitIndexEntry>{}
        : _entryMap(
            await _flattenTree((await requireCommit(baseId)).treeId, ''),
          );
    final indexEntries = _entryMap(index.entries);
    return await _diffEntryMaps(baseEntries, indexEntries);
  }

  /// Diffs the index against the working tree.
  ///
  /// Untracked files are excluded unless [includeUntracked] is true. Ignored
  /// untracked files remain excluded. Binary detection uses a NUL-byte check.
  Future<GitDiff> diffWorktree({bool includeUntracked = false}) async {
    await _requireWorktree();
    final index = await readIndex();
    _requireResolvedIndex(index);
    final indexEntries = _entryMap(index.entries);
    final headEntries = _entryMap(await _allHeadIndexEntries());
    final trackedPaths = <String>{...headEntries.keys, ...indexEntries.keys};
    final worktreeEntries = <String, _WorkingTreeEntry>{};
    await _collectWorktreeEntries(
      directory.path,
      '',
      indexEntries,
      worktreeEntries,
      await _fileModeEnabled(),
      await _loadIgnoreRules(),
      trackedPaths,
      await backend.hashAlgorithm,
    );
    final comparedEntries = <String, GitIndexEntry>{
      for (final entry in worktreeEntries.entries)
        if (includeUntracked || trackedPaths.contains(entry.key))
          entry.key: GitIndexEntry(
            path: entry.key,
            mode: entry.value.mode,
            objectId: entry.value.objectId,
          ),
    };
    return await _diffEntryMaps(
      indexEntries,
      comparedEntries,
      newBinaryByPath: {
        for (final entry in worktreeEntries.entries)
          entry.key: entry.value.isBinary,
      },
      newContentByPath: {
        for (final entry in worktreeEntries.entries)
          entry.key: entry.value.content,
      },
    );
  }

  /// Finds a deterministic nearest common ancestor of two commits.
  ///
  /// If multiple common ancestors are equally near, the lexically smallest
  /// object ID is selected. Returns `null` for unrelated histories.
  Future<GitObjectId?> mergeBase(
    GitObjectId firstCommitId,
    GitObjectId secondCommitId,
  ) async {
    final firstDistances = await _ancestorDistances(firstCommitId);
    final secondDistances = await _ancestorDistances(secondCommitId);
    final commonAncestors = firstDistances.keys
        .where(secondDistances.containsKey)
        .toList();
    if (commonAncestors.isEmpty) return null;
    commonAncestors.sort((left, right) {
      final leftFirst = firstDistances[left]!;
      final leftSecond = secondDistances[left]!;
      final rightFirst = firstDistances[right]!;
      final rightSecond = secondDistances[right]!;
      final byTotal = (leftFirst + leftSecond).compareTo(
        rightFirst + rightSecond,
      );
      if (byTotal != 0) return byTotal;
      final byMaximum = (leftFirst > leftSecond ? leftFirst : leftSecond)
          .compareTo(rightFirst > rightSecond ? rightFirst : rightSecond);
      return byMaximum != 0 ? byMaximum : left.hex.compareTo(right.hex);
    });
    return commonAncestors.first;
  }

  /// Plans a path-level three-way merge without changing repository state.
  ///
  /// A path changed differently on both sides is returned as a conflict. Text
  /// content is not merged line-by-line. Unrelated histories are unsupported.
  Future<GitMergeResult> planMerge(
    GitObjectId oursCommitId,
    GitObjectId theirsCommitId,
  ) async {
    final baseCommitId = await mergeBase(oursCommitId, theirsCommitId);
    if (baseCommitId == null) {
      throw const UnsupportedGitFormatException(
        'Merging unrelated histories is not supported.',
      );
    }
    final baseCommit = await requireCommit(baseCommitId);
    final oursCommit = await requireCommit(oursCommitId);
    final theirsCommit = await requireCommit(theirsCommitId);
    return _planMergeEntries(
      baseCommitId: baseCommitId,
      baseEntries: _entryMap(await _flattenTree(baseCommit.treeId, '')),
      oursEntries: _entryMap(await _flattenTree(oursCommit.treeId, '')),
      theirsEntries: _entryMap(await _flattenTree(theirsCommit.treeId, '')),
    );
  }

  /// Plans a path-level cherry-pick onto [ontoCommitId] or HEAD.
  ///
  /// The picked commit must have exactly one parent. This operation is
  /// non-mutating and reports conflicts in the same form as [planMerge].
  Future<GitMergeResult> planCherryPick(
    GitObjectId commitId, {
    GitObjectId? ontoCommitId,
  }) async {
    final pickedCommit = await requireCommit(commitId);
    if (pickedCommit.parentIds.length != 1) {
      throw const UnsupportedGitFormatException(
        'Cherry-picking root and merge commits is not supported.',
      );
    }
    final ontoId = ontoCommitId ?? (await readHead()).objectId;
    if (ontoId == null) {
      throw const UnsupportedGitFormatException(
        'Cherry-pick requires HEAD to point to a commit.',
      );
    }
    final parent = await requireCommit(pickedCommit.parentIds.single);
    final onto = await requireCommit(ontoId);
    return _planMergeEntries(
      baseCommitId: pickedCommit.parentIds.single,
      baseEntries: _entryMap(await _flattenTree(parent.treeId, '')),
      oursEntries: _entryMap(await _flattenTree(onto.treeId, '')),
      theirsEntries: _entryMap(await _flattenTree(pickedCommit.treeId, '')),
    );
  }

  /// Plans the inverse of [commitId] onto [ontoCommitId] or HEAD.
  ///
  /// The reverted commit must have exactly one parent. This operation is
  /// non-mutating and reports conflicts in the same form as [planMerge].
  Future<GitMergeResult> planRevert(
    GitObjectId commitId, {
    GitObjectId? ontoCommitId,
  }) async {
    final revertedCommit = await requireCommit(commitId);
    if (revertedCommit.parentIds.length != 1) {
      throw const UnsupportedGitFormatException(
        'Reverting root and merge commits is not supported.',
      );
    }
    final ontoId = ontoCommitId ?? (await readHead()).objectId;
    if (ontoId == null) {
      throw const UnsupportedGitFormatException(
        'Revert requires HEAD to point to a commit.',
      );
    }
    final parent = await requireCommit(revertedCommit.parentIds.single);
    final onto = await requireCommit(ontoId);
    return _planMergeEntries(
      baseCommitId: commitId,
      baseEntries: _entryMap(await _flattenTree(revertedCommit.treeId, '')),
      oursEntries: _entryMap(await _flattenTree(onto.treeId, '')),
      theirsEntries: _entryMap(await _flattenTree(parent.treeId, '')),
    );
  }

  GitMergeResult _planMergeEntries({
    required GitObjectId baseCommitId,
    required Map<String, GitIndexEntry> baseEntries,
    required Map<String, GitIndexEntry> oursEntries,
    required Map<String, GitIndexEntry> theirsEntries,
  }) {
    final paths = <String>{
      ...baseEntries.keys,
      ...oursEntries.keys,
      ...theirsEntries.keys,
    }.toList()..sort();
    final mergedEntries = <String, GitIndexEntry>{};
    final conflicts = <GitMergeConflict>[];
    for (final path in paths) {
      final base = baseEntries[path];
      final ours = oursEntries[path];
      final theirs = theirsEntries[path];
      if (_sameSnapshotEntry(ours, theirs)) {
        if (ours != null) mergedEntries[path] = ours;
      } else if (_sameSnapshotEntry(base, ours)) {
        if (theirs != null) mergedEntries[path] = theirs;
      } else if (_sameSnapshotEntry(base, theirs)) {
        if (ours != null) mergedEntries[path] = ours;
      } else {
        conflicts.add(
          GitMergeConflict(
            path: path,
            baseEntry: base,
            oursEntry: ours,
            theirsEntry: theirs,
          ),
        );
      }
    }
    final occupiedPaths = <String>{
      ...mergedEntries.keys,
      ...conflicts.map((conflict) => conflict.path),
    };
    final pathCollisions = <String>{};
    for (final path in occupiedPaths) {
      var parent = '';
      final components = path.split('/');
      for (final component in components.take(components.length - 1)) {
        parent = parent.isEmpty ? component : '$parent/$component';
        if (occupiedPaths.contains(parent) &&
            (mergedEntries.containsKey(path) ||
                mergedEntries.containsKey(parent))) {
          pathCollisions
            ..add(parent)
            ..add(path);
        }
      }
    }
    for (final path in pathCollisions) {
      mergedEntries.remove(path);
      conflicts
        ..removeWhere((conflict) => conflict.path == path)
        ..add(
          GitMergeConflict(
            path: path,
            baseEntry: baseEntries[path],
            oursEntry: oursEntries[path],
            theirsEntry: theirsEntries[path],
          ),
        );
    }
    return GitMergeResult(
      baseCommitId: baseCommitId,
      entries: mergedEntries.values.toList(),
      conflicts: conflicts,
    );
  }

  /// Applies a full-file text patch to the worktree without staging it.
  ///
  /// The patch must use the single-hunk format produced by [GitDiff.toPatch].
  /// File contents are checked against the patch's old side before any file is
  /// changed. [reverse] applies the opposite direction.
  Future<void> applyPatch(String patch, {bool reverse = false}) async {
    await _requireWorktree();
    final patchFiles = _parsePatch(patch);
    final applications = <_PatchApplication>[];
    final paths = <String>{};
    for (final patchFile in patchFiles) {
      final rawPath = patchFile.oldPath ?? patchFile.newPath;
      if (rawPath == null) {
        throw const FormatException('Patch entry has no path.');
      }
      final path = _normalizeWorktreePath(rawPath);
      if (!paths.add(path)) {
        throw FormatException('Patch contains duplicate path "$path".');
      }
      _checkNoSymlinkParents(path);
      final expectedContent = reverse
          ? patchFile.newContent
          : patchFile.oldContent;
      final replacementContent = reverse
          ? patchFile.oldContent
          : patchFile.newContent;
      final absolutePath = _absoluteWorktreePath(path);
      final type = FileSystemEntity.typeSync(absolutePath, followLinks: false);
      if (expectedContent == null) {
        if (type != FileSystemEntityType.notFound) {
          throw GitWorktreeConflictException([path]);
        }
      } else {
        if (type != FileSystemEntityType.file ||
            !_bytesEqual(
              await File(absolutePath).readAsBytes(),
              expectedContent,
            )) {
          throw GitWorktreeConflictException([path]);
        }
      }
      applications.add(
        _PatchApplication(path: path, content: replacementContent),
      );
    }
    for (final path in paths) {
      var parent = '';
      final components = path.split('/');
      for (final component in components.take(components.length - 1)) {
        parent = parent.isEmpty ? component : '$parent/$component';
        if (paths.contains(parent)) {
          throw FormatException(
            'Patch contains a file and one of its descendants: $parent, $path.',
          );
        }
      }
    }

    for (final application in applications) {
      final absolutePath = _absoluteWorktreePath(application.path);
      if (application.content == null) {
        await File(absolutePath).delete();
      } else {
        await File(absolutePath).parent.create(recursive: true);
        await File(absolutePath)
            .writeAsBytes(application.content!, flush: true);
      }
    }
  }

  /// Checks out [commitId], detaching HEAD.
  ///
  /// Checkout is refused if the index or worktree has any changes or
  /// untracked files. Gitlinks are not supported.
  Future<void> checkout(GitObjectId commitId) async {
    await _requireWorktree();
    await _requireCleanWorktree();
    await _materializeCommit(commitId);
    await backend.setHeadDetached(commitId);
  }

  /// Checks out a local branch and attaches HEAD to it.
  Future<void> checkoutBranch(String name) async {
    await _requireWorktree();
    await _requireCleanWorktree();
    final reference = _namedRef('refs/heads/', name);
    final commitId = await resolveRef(reference);
    if (commitId == null) throw GitReferenceNotFoundException(reference);
    await requireCommit(commitId);
    await _materializeCommit(
      commitId,
      beforeInstall: () async {
        if (await resolveRef(reference) != commitId) {
          throw GitReferenceConflictException(
            reference,
            'The branch changed while checkout was being prepared.',
          );
        }
      },
    );
    await backend.setSymbolicRef('HEAD', reference);
  }

  /// Resets the current attached branch and worktree to [commitId].
  ///
  /// Reset is refused when the index or worktree has changes or untracked
  /// files. Detached HEAD is not supported by this operation.
  Future<void> reset(GitObjectId commitId) async {
    await _requireWorktree();
    await _requireCleanWorktree();
    final head = await readHead();
    final reference = head.target;
    if (reference == null) {
      throw const UnsupportedGitFormatException(
        'Reset requires HEAD to be attached to a branch.',
      );
    }
    await _materializeCommit(
      commitId,
      beforeInstall: () async {
        if (head.objectId == null) {
          await backend.createRef(reference, commitId);
        } else {
          await backend.updateRef(
            reference,
            commitId,
            expectedOld: head.objectId,
          );
        }
      },
    );
  }

  /// Removes staged changes for [path], restoring its HEAD version when
  /// present.
  Future<void> unstage(String path) async {
    await _requireWorktree();
    final relativePath = _normalizeWorktreePath(path);
    final index = await readIndex();
    final restored = await _headIndexEntries(relativePath);
    final updatedEntries = index.entries.where((entry) {
      return entry.path != relativePath &&
          !entry.path.startsWith('$relativePath/');
    }).toList()..addAll(restored);
    await writeIndex(
      GitIndex(
        version: index.version,
        hashAlgorithm: index.hashAlgorithm,
        entries: updatedEntries,
      ),
    );
  }

  /// Reads an object by ID, or returns `null` if it is absent.
  Future<GitStoredObject?> readObject(GitObjectId id) => backend.readObject(id);

  /// Streams the raw content of a blob without constructing a [GitBlob].
  ///
  /// The stream throws if [id] is missing or identifies a non-blob object.
  /// Fully consume a pure-Dart stream to verify the stored object's hash; the
  /// native backend delegates integrity behavior to Git.
  Stream<List<int>> readBlobStream(GitObjectId id) =>
      backend.readBlobStream(id);

  /// Writes blob [content] incrementally and returns its object ID.
  ///
  /// [size] must equal the total number of bytes emitted by [content].
  Future<GitObjectId> writeBlobStream(
    Stream<List<int>> content, {
    required int size,
  }) => backend.writeBlobStream(content, size: size);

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

  /// Reads [id] as a commit, returning `null` when the object is absent.
  /// Throws [GitObjectFormatException] if it exists but is not a commit.
  Future<GitCommit?> readCommit(GitObjectId id) =>
      _readObjectAs<GitCommit>(id, 'commit');

  /// Reads [id] as a commit, throwing if it is absent or has another type.
  Future<GitCommit> requireCommit(GitObjectId id) =>
      _requireObjectAs<GitCommit>(id, 'commit');

  /// Reads [id] as a tree, returning `null` when the object is absent.
  Future<GitTree?> readTree(GitObjectId id) =>
      _readObjectAs<GitTree>(id, 'tree');

  /// Reads [id] as a tree, throwing if it is absent or has another type.
  Future<GitTree> requireTree(GitObjectId id) =>
      _requireObjectAs<GitTree>(id, 'tree');

  /// Reads [id] as a blob, returning `null` when the object is absent.
  Future<GitBlob?> readBlob(GitObjectId id) =>
      _readObjectAs<GitBlob>(id, 'blob');

  /// Reads [id] as a blob, throwing if it is absent or has another type.
  Future<GitBlob> requireBlob(GitObjectId id) =>
      _requireObjectAs<GitBlob>(id, 'blob');

  /// Reads the root tree named by [commitId].
  Future<GitTree> readCommitTree(GitObjectId commitId) async {
    final commit = await requireCommit(commitId);
    return await requireTree(commit.treeId);
  }

  /// Resolves [path] inside [commitId], returning `null` if it is not present.
  ///
  /// Paths use `/` separators. An empty path returns the root tree. Symlink
  /// entries are returned as blobs; gitlinks are not recursively traversed.
  Future<GitObject?> readCommitPath(GitObjectId commitId, String path) async {
    if (path.startsWith('/') || path.contains('\x00')) {
      throw ArgumentError.value(path, 'path', 'Invalid repository path.');
    }
    final segments = path.isEmpty ? <String>[] : path.split('/');
    if (segments.any(
      (segment) => segment.isEmpty || segment == '.' || segment == '..',
    )) {
      throw ArgumentError.value(path, 'path', 'Invalid repository path.');
    }

    var tree = await readCommitTree(commitId);
    if (segments.isEmpty) return tree;
    for (var index = 0; index < segments.length; index++) {
      GitTreeEntry? found;
      for (final entry in tree.entries) {
        if (entry.name == segments[index]) {
          found = entry;
          break;
        }
      }
      if (found == null) return null;

      final isLast = index == segments.length - 1;
      if (!isLast) {
        if (!found.isDirectory) return null;
        tree = await requireTree(found.objectId);
        continue;
      }

      if (found.isDirectory) return await requireTree(found.objectId);
      if (found.mode == GitFileMode.gitlink) {
        final linkedCommit = await readTypedObject(found.objectId);
        if (linkedCommit == null) return null;
        if (linkedCommit is GitCommit) return linkedCommit;
        throw GitObjectFormatException(
          'Gitlink ${found.name} does not point to a commit.',
          objectId: found.objectId,
        );
      }
      return await requireBlob(found.objectId);
    }
    return null;
  }

  /// Walks commits from [start] (or HEAD) in depth-first parent order.
  ///
  /// Each commit is returned once. Set [firstParentOnly] to follow only the
  /// first parent of each commit. An unborn HEAD returns an empty list; a
  /// missing or non-commit start object throws. [limit] caps the result count.
  Future<List<GitCommit>> walkHistory({
    GitObjectId? start,
    int? limit,
    bool firstParentOnly = false,
  }) async {
    if (limit != null && limit < 0) {
      throw ArgumentError.value(limit, 'limit', 'Must not be negative.');
    }
    if (limit == 0) return [];

    final startId = start ?? await resolveRef('HEAD');
    if (startId == null) return [];
    final pending = <GitObjectId>[startId];
    final visited = <GitObjectId>{};
    final commits = <GitCommit>[];
    while (pending.isNotEmpty && (limit == null || commits.length < limit)) {
      final id = pending.removeLast();
      if (!visited.add(id)) continue;
      final commit = await requireCommit(id);
      commits.add(commit);
      final parents = firstParentOnly
          ? commit.parentIds.take(1)
          : commit.parentIds;
      pending.addAll(parents.toList().reversed);
    }
    return commits;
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

  /// Re-packs repository objects using native Git.
  ///
  /// This operation is unavailable with the pure-Dart backend.
  Future<void> repack() => backend.repack();

  /// Runs native Git garbage collection on the repository.
  ///
  /// This operation is unavailable with the pure-Dart backend.
  Future<void> garbageCollect() => backend.garbageCollect();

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
    if (expectedOld != null) {
      requireRefIdAlgorithm(expectedOld, await backend.hashAlgorithm);
    }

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

  /// Lists configured remotes from local repository configuration, sorted by
  /// remote name.
  Future<List<GitRemote>> listRemotes() => backend.listRemotes();

  /// Returns the configured remote named [name], or `null` if absent.
  Future<GitRemote?> getRemote(String name) => backend.getRemote(name);

  /// Adds a configured remote named [name] pointing to [url].
  ///
  /// When [fetchRefspecs] is omitted, configures Git's default fetch refspec
  /// `+refs/heads/*:refs/remotes/<name>/*`.
  Future<GitRemote> addRemote(
    String name,
    String url, {
    String? pushUrl,
    List<String>? fetchRefspecs,
  }) => backend.addRemote(
    name,
    url,
    pushUrl: pushUrl,
    fetchRefspecs: fetchRefspecs,
  );

  /// Updates the primary URL of an existing remote.
  Future<GitRemote> setRemoteUrl(String name, String url) =>
      backend.setRemoteUrl(name, url);

  /// Sets or clears (`null`) the push URL override of an existing remote.
  Future<GitRemote> setRemotePushUrl(String name, String? pushUrl) =>
      backend.setRemotePushUrl(name, pushUrl);

  /// Removes a remote configuration and its remote-tracking refs, returning
  /// `false` if the remote was not configured.
  Future<bool> removeRemote(String name) => backend.removeRemote(name);

  /// Fetches objects and refs from [remote] (a configured remote name or URL).
  ///
  /// Delegates to native Git; throws [GitOperationNotSupportedException] on
  /// the pure-Dart backend.
  Future<void> fetch({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool prune = false,
    bool tags = false,
  }) => backend.fetch(
    remote: remote,
    refspecs: refspecs,
    prune: prune,
    tags: tags,
  );

  /// Pushes refs to [remote] (a configured remote name or URL).
  ///
  /// Delegates to native Git; throws [GitOperationNotSupportedException] on
  /// the pure-Dart backend.
  Future<void> push({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool force = false,
    bool tags = false,
    bool delete = false,
  }) => backend.push(
    remote: remote,
    refspecs: refspecs,
    force: force,
    tags: tags,
    delete: delete,
  );

  /// Lists remote-tracking branches under `refs/remotes/`, or under
  /// `refs/remotes/<remote>/` when [remote] is specified.
  ///
  /// Excludes symbolic `HEAD` pointers such as `refs/remotes/origin/HEAD`.
  Future<List<GitNamedRef>> listRemoteBranches({String? remote}) async {
    final prefix = remote == null
        ? 'refs/remotes/'
        : () {
            validateRemoteName(remote);
            return 'refs/remotes/$remote/';
          }();
    final refs = await _listNamedRefs(prefix);
    final branches = <GitNamedRef>[];
    for (final ref in refs) {
      if ((ref.name == 'HEAD' || ref.name.endsWith('/HEAD')) &&
          await backend.readSymbolicRef('$prefix${ref.name}') != null) {
        continue;
      }
      branches.add(ref);
    }
    return branches;
  }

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

  Future<void> _requireCleanWorktree() async {
    final currentStatus = await status();
    if (!currentStatus.isClean) {
      throw GitWorktreeConflictException(
        currentStatus.entries.map((entry) => entry.path).toList(),
      );
    }
  }

  Future<void> _materializeCommit(
    GitObjectId commitId, {
    Future<void> Function()? beforeInstall,
  }) async {
    final commit = await requireCommit(commitId);
    final entries = await _flattenTree(commit.treeId, '');
    final checkoutFiles = <String, _CheckoutFile>{};
    for (final entry in entries) {
      _normalizeWorktreePath(entry.path);
      if (entry.mode == GitFileMode.gitlink) {
        throw UnsupportedGitFormatException(
          'Checking out submodules is not supported: ${entry.path}',
        );
      }
      final blob = await requireBlob(entry.objectId);
      final linkTarget = entry.mode == GitFileMode.symbolicLink
          ? _decodeSymlinkTarget(entry.path, blob, entry.objectId)
          : null;
      checkoutFiles[entry.path] = _CheckoutFile(
        entry: entry,
        blob: blob,
        linkTarget: linkTarget,
      );
    }

    final index = await readIndex();
    _preflightCheckout(checkoutFiles, {
      for (final entry in index.entries) entry.path,
    });
    await beforeInstall?.call();
    for (final current in index.entries.where((entry) => entry.stage == 0)) {
      if (checkoutFiles.containsKey(current.path)) continue;
      final path = _absoluteWorktreePath(current.path);
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        await File(path).delete();
      } else if (type == FileSystemEntityType.link) {
        await Link(path).delete();
      } else if (type != FileSystemEntityType.notFound) {
        throw GitWorktreeConflictException([current.path]);
      }
    }

    for (final file in checkoutFiles.values) {
      final path = _absoluteWorktreePath(file.entry.path);
      await File(path).parent.create(recursive: true);
      final existingType = FileSystemEntity.typeSync(path, followLinks: false);
      if (existingType == FileSystemEntityType.file) {
        await File(path).delete();
      } else if (existingType == FileSystemEntityType.link) {
        await Link(path).delete();
      }
      if (file.linkTarget != null) {
        await Link(path).create(file.linkTarget!);
      } else {
        await File(path).writeAsBytes(file.blob.content, flush: true);
        await _setCheckoutFileMode(path, file.entry.mode);
      }
    }
    await writeIndex(
      GitIndex(
        version: index.version,
        hashAlgorithm: index.hashAlgorithm,
        entries: checkoutFiles.values.map((file) => file.entry).toList(),
      ),
    );
  }

  void _preflightCheckout(
    Map<String, _CheckoutFile> checkoutFiles,
    Set<String> trackedPaths,
  ) {
    for (final path in checkoutFiles.keys) {
      final components = path.split('/');
      var parent = '';
      for (final component in components.take(components.length - 1)) {
        parent = parent.isEmpty ? component : '$parent/$component';
        final parentType = FileSystemEntity.typeSync(
          _absoluteWorktreePath(parent),
          followLinks: false,
        );
        if (parentType != FileSystemEntityType.notFound &&
            parentType != FileSystemEntityType.directory) {
          throw GitWorktreeConflictException([path]);
        }
      }
      final pathType = FileSystemEntity.typeSync(
        _absoluteWorktreePath(path),
        followLinks: false,
      );
      if (pathType == FileSystemEntityType.directory ||
          (pathType != FileSystemEntityType.notFound &&
              pathType != FileSystemEntityType.file &&
              pathType != FileSystemEntityType.link) ||
          (pathType != FileSystemEntityType.notFound &&
              !trackedPaths.contains(path))) {
        throw GitWorktreeConflictException([path]);
      }
    }
  }

  static String _decodeSymlinkTarget(
    String path,
    GitBlob blob,
    GitObjectId objectId,
  ) {
    try {
      final target = blob.text;
      if (target.contains('\x00')) {
        throw const FormatException('Symlink target contains NUL.');
      }
      return target;
    } on FormatException catch (error) {
      throw GitObjectFormatException(
        'Symlink target for "$path" is invalid: ${error.message}',
        objectId: objectId,
      );
    }
  }

  Future<List<GitIndexEntry>> _allHeadIndexEntries() async {
    final head = await readHead();
    final headId = head.objectId;
    if (headId == null) return [];
    final commit = await requireCommit(headId);
    return await _flattenTree(commit.treeId, '');
  }

  Future<void> _collectWorktreeEntries(
    String absoluteDirectory,
    String relativeDirectory,
    Map<String, GitIndexEntry> indexedEntries,
    Map<String, _WorkingTreeEntry> worktreeEntries,
    bool fileModeEnabled,
    List<_IgnoreRule> ignoreRules,
    Set<String> trackedPaths,
    GitHashAlgorithm hashAlgorithm,
  ) async {
    await for (final entity in Directory(
      absoluteDirectory,
    ).list(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name == '.git') continue;
      final path = relativeDirectory.isEmpty
          ? name
          : '$relativeDirectory/$name';
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        await _collectWorktreeEntries(
          entity.path,
          path,
          indexedEntries,
          worktreeEntries,
          fileModeEnabled,
          [...ignoreRules, ..._readIgnoreRules(path)],
          trackedPaths,
          hashAlgorithm,
        );
      } else if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        if (!_isIgnored(path, false, ignoreRules) ||
            trackedPaths.contains(path)) {
          final isLink = type == FileSystemEntityType.link;
          final content = isLink
              ? utf8.encode(await Link(entity.path).target())
              : await File(entity.path).readAsBytes();
          final stat = isLink ? null : File(entity.path).statSync();
          worktreeEntries[path] = _WorkingTreeEntry(
            objectId: GitBlob(content).idFor(hashAlgorithm),
            content: content,
            mode: _modeForFile(
              isLink: isLink,
              stat: stat,
              existing: indexedEntries[path],
              fileModeEnabled: fileModeEnabled,
            ),
            isBinary: _containsNul(content),
          );
        }
      } else if (type != FileSystemEntityType.notFound) {
        throw UnsupportedGitFormatException(
          'Cannot inspect $path: unsupported filesystem entry type.',
        );
      }
    }
  }

  GitFileMode _modeForFile({
    required bool isLink,
    required FileStat? stat,
    required GitIndexEntry? existing,
    required bool fileModeEnabled,
  }) {
    if (isLink) return GitFileMode.symbolicLink;
    if (!fileModeEnabled) {
      return existing?.mode == GitFileMode.executableFile
          ? GitFileMode.executableFile
          : GitFileMode.regularFile;
    }
    if (!Platform.isWindows && stat != null && (stat.mode & 0x49) != 0) {
      return GitFileMode.executableFile;
    }
    return GitFileMode.regularFile;
  }

  static GitStatusChange? _compareIndexToHead(
    GitIndexEntry? head,
    GitIndexEntry? index,
  ) {
    if (head == null) return index == null ? null : GitStatusChange.added;
    if (index == null) return GitStatusChange.deleted;
    return _compareEntries(
      head.objectId,
      head.mode,
      index.objectId,
      index.mode,
    );
  }

  static GitStatusChange? _compareWorktreeToIndex(
    String path,
    Map<String, GitIndexEntry> headEntries,
    Map<String, GitIndexEntry> indexedEntries,
    Map<String, _WorkingTreeEntry> worktreeEntries,
  ) {
    final index = indexedEntries[path];
    final worktree = worktreeEntries[path];
    if (index == null) {
      if (worktree == null) return null;
      return headEntries.containsKey(path)
          ? GitStatusChange.added
          : GitStatusChange.untracked;
    }
    if (worktree == null) return GitStatusChange.deleted;
    return _compareEntries(
      index.objectId,
      index.mode,
      worktree.objectId,
      worktree.mode,
    );
  }

  static GitStatusChange? _compareEntries(
    GitObjectId leftId,
    GitFileMode leftMode,
    GitObjectId rightId,
    GitFileMode rightMode,
  ) {
    if (leftId == rightId && leftMode == rightMode) return null;
    if (_isDifferentEntryType(leftMode, rightMode)) {
      return GitStatusChange.typeChanged;
    }
    return GitStatusChange.modified;
  }

  static bool _isDifferentEntryType(GitFileMode left, GitFileMode right) =>
      (left == GitFileMode.symbolicLink) !=
          (right == GitFileMode.symbolicLink) ||
      (left == GitFileMode.gitlink) != (right == GitFileMode.gitlink);

  Future<Map<GitObjectId, int>> _ancestorDistances(
    GitObjectId startCommitId,
  ) async {
    final distances = <GitObjectId, int>{};
    final pending = <(GitObjectId, int)>[(startCommitId, 0)];
    for (var index = 0; index < pending.length; index++) {
      final (commitId, distance) = pending[index];
      final knownDistance = distances[commitId];
      if (knownDistance != null && knownDistance <= distance) continue;
      distances[commitId] = distance;
      final commit = await requireCommit(commitId);
      for (final parentId in commit.parentIds) {
        pending.add((parentId, distance + 1));
      }
    }
    return distances;
  }

  static bool _sameSnapshotEntry(GitIndexEntry? left, GitIndexEntry? right) =>
      left == null
      ? right == null
      : right != null &&
            left.objectId == right.objectId &&
            left.mode == right.mode;

  static Map<String, GitIndexEntry> _entryMap(
    Iterable<GitIndexEntry> entries,
  ) => {
    for (final entry in entries)
      if (entry.stage == 0) entry.path: entry,
  };

  static void _requireResolvedIndex(GitIndex index) {
    if (index.entries.any((entry) => entry.stage != 0)) {
      throw const UnsupportedGitFormatException(
        'Diffing an index with unresolved conflicts is not supported.',
      );
    }
  }

  Future<GitDiff> _diffEntryMaps(
    Map<String, GitIndexEntry> oldEntries,
    Map<String, GitIndexEntry> newEntries, {
    Map<String, bool> newBinaryByPath = const {},
    Map<String, List<int>> newContentByPath = const {},
  }) async {
    final paths = <String>{...oldEntries.keys, ...newEntries.keys}.toList()
      ..sort();
    final differences = <GitDiffEntry>[];
    for (final path in paths) {
      final oldEntry = oldEntries[path];
      final newEntry = newEntries[path];
      if (oldEntry != null &&
          newEntry != null &&
          oldEntry.objectId == newEntry.objectId &&
          oldEntry.mode == newEntry.mode) {
        continue;
      }

      final change = oldEntry == null
          ? GitDiffChange.added
          : newEntry == null
          ? GitDiffChange.deleted
          : _isDifferentEntryType(oldEntry.mode, newEntry.mode)
          ? GitDiffChange.typeChanged
          : GitDiffChange.modified;
      List<int>? oldContent;
      List<int>? newContent;
      var isBinary = false;
      if (oldEntry != null && oldEntry.mode != GitFileMode.gitlink) {
        oldContent = (await requireBlob(oldEntry.objectId)).content;
        isBinary = _containsNul(oldContent);
      }
      if (newEntry != null && newEntry.mode != GitFileMode.gitlink) {
        newContent =
            newContentByPath[path] ??
            (await requireBlob(newEntry.objectId)).content;
        isBinary =
            isBinary || (newBinaryByPath[path] ?? _containsNul(newContent));
      }
      differences.add(
        GitDiffEntry(
          path: path,
          change: change,
          isBinary: isBinary,
          oldObjectId: oldEntry?.objectId,
          newObjectId: newEntry?.objectId,
          oldMode: oldEntry?.mode,
          newMode: newEntry?.mode,
          oldContent: oldContent,
          newContent: newContent,
        ),
      );
    }
    return GitDiff(entries: differences);
  }

  List<_ParsedPatchFile> _parsePatch(String patch) {
    if (patch.isEmpty) return [];
    final lines = patch.split('\n');
    final files = <_ParsedPatchFile>[];
    var cursor = 0;
    while (cursor < lines.length) {
      if (lines[cursor].isEmpty && cursor == lines.length - 1) break;
      if (!lines[cursor].startsWith('--- ')) {
        throw const FormatException('Expected a unified patch file header.');
      }
      final oldPath = _parsePatchPath(lines[cursor++].substring(4), 'a/');
      if (cursor >= lines.length || !lines[cursor].startsWith('+++ ')) {
        throw const FormatException(
          'Missing unified patch destination header.',
        );
      }
      final newPath = _parsePatchPath(lines[cursor++].substring(4), 'b/');
      if (oldPath != null && newPath != null && oldPath != newPath) {
        throw const FormatException('Rename patches are not supported.');
      }
      if (oldPath == null && newPath == null) {
        throw const FormatException('Patch entry has no file path.');
      }
      final targetPath = oldPath ?? newPath!;
      if (targetPath.contains('\r') || targetPath.contains('\t')) {
        throw const FormatException(
          'Patch paths cannot contain control characters.',
        );
      }

      if (cursor >= lines.length) {
        throw const FormatException('Missing unified patch hunk.');
      }
      final hunkMatch = RegExp(r'^@@ -(\d+),(\d+) \+(\d+),(\d+) @@$')
          .firstMatch(lines[cursor++]);
      if (hunkMatch == null) {
        throw const FormatException('Unsupported unified patch hunk header.');
      }
      final oldStart = int.parse(hunkMatch.group(1)!);
      final oldCount = int.parse(hunkMatch.group(2)!);
      final newStart = int.parse(hunkMatch.group(3)!);
      final newCount = int.parse(hunkMatch.group(4)!);
      if (oldStart != (oldCount == 0 ? 0 : 1) ||
          newStart != (newCount == 0 ? 0 : 1)) {
        throw const FormatException(
          'Only full-file replacement hunks are supported.',
        );
      }
      final oldLines = <String>[];
      final newLines = <String>[];
      var oldHasFinalNewline = true;
      var newHasFinalNewline = true;
      String? previousPrefix;

      while (cursor < lines.length) {
        final line = lines[cursor];
        if (line == r'\ No newline at end of file') {
          cursor++;
          switch (previousPrefix) {
            case '-':
              oldHasFinalNewline = false;
            case '+':
              newHasFinalNewline = false;
            case ' ':
              oldHasFinalNewline = false;
              newHasFinalNewline = false;
            default:
              throw const FormatException('Misplaced no-newline marker.');
          }
          continue;
        }
        if (oldLines.length == oldCount && newLines.length == newCount) break;
        cursor++;
        if (line.isEmpty) {
          throw const FormatException('Invalid unified patch line.');
        }
        final prefix = line[0];
        final content = line.substring(1);
        switch (prefix) {
          case '-':
            oldLines.add(content);
          case '+':
            newLines.add(content);
          case ' ':
            oldLines.add(content);
            newLines.add(content);
          default:
            throw const FormatException('Unsupported unified patch line.');
        }
        previousPrefix = prefix;
        if (oldLines.length > oldCount || newLines.length > newCount) {
          throw const FormatException('Patch hunk exceeds its declared size.');
        }
      }
      if (oldLines.length != oldCount || newLines.length != newCount) {
        throw const FormatException('Patch hunk is truncated.');
      }
      if (cursor < lines.length && lines[cursor].startsWith('@@ ')) {
        throw const FormatException(
          'Multiple hunks per file are not supported.',
        );
      }
      final oldContent = oldPath == null
          ? null
          : _encodePatchLines(oldLines, oldHasFinalNewline);
      final newContent = newPath == null
          ? null
          : _encodePatchLines(newLines, newHasFinalNewline);
      files.add(
        _ParsedPatchFile(
          oldPath: oldPath,
          newPath: newPath,
          oldContent: oldContent,
          newContent: newContent,
        ),
      );
    }
    return files;
  }

  static String? _parsePatchPath(String value, String prefix) {
    if (value == '/dev/null') return null;
    if (!value.startsWith(prefix)) {
      throw const FormatException('Unsupported unified patch path header.');
    }
    final path = value.substring(prefix.length);
    if (path.isEmpty) throw const FormatException('Patch path is empty.');
    return path;
  }

  static List<int> _encodePatchLines(List<String> lines, bool hasFinalNewline) {
    if (lines.isEmpty) return [];
    final text = lines.join('\n') + (hasFinalNewline ? '\n' : '');
    return utf8.encode(text);
  }

  static bool _bytesEqual(List<int> left, List<int> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  static bool _containsNul(List<int> content) => content.contains(0);

  static Map<String, String> _detectStagedRenames(
    Map<String, GitStatusChange> changes,
    Map<String, GitIndexEntry> headEntries,
    Map<String, GitIndexEntry> indexedEntries,
  ) {
    final deleted = changes.entries
        .where((entry) => entry.value == GitStatusChange.deleted)
        .map((entry) => entry.key)
        .toList();
    final added = changes.entries
        .where((entry) => entry.value == GitStatusChange.added)
        .map((entry) => entry.key)
        .toList();
    final matches = <String, String>{};
    for (final newPath in added) {
      final newEntry = indexedEntries[newPath]!;
      final candidates = deleted.where((oldPath) {
        final oldEntry = headEntries[oldPath]!;
        return oldEntry.objectId == newEntry.objectId &&
            oldEntry.mode == newEntry.mode;
      }).toList();
      if (candidates.length == 1) matches[newPath] = candidates.single;
    }

    final oldPathCounts = <String, int>{};
    for (final oldPath in matches.values) {
      oldPathCounts.update(oldPath, (count) => count + 1, ifAbsent: () => 1);
    }
    final renamedFrom = <String, String>{};
    for (final match in matches.entries) {
      if (oldPathCounts[match.value] == 1) {
        changes[match.key] = GitStatusChange.renamed;
        changes.remove(match.value);
        renamedFrom[match.key] = match.value;
      }
    }
    return renamedFrom;
  }

  Future<void> _requireWorktree() async {
    final bare = (await getConfig('core.bare'))?.toLowerCase();
    final gitMarker = File('${directory.path}${Platform.pathSeparator}.git');
    final hasWorktreeMarker =
        Directory(gitMarker.path).existsSync() || gitMarker.existsSync();
    final isBareLayout =
        File('${directory.path}${Platform.pathSeparator}HEAD').existsSync() &&
        Directory('${directory.path}${Platform.pathSeparator}objects')
            .existsSync();
    if (const {'true', 'yes', 'on', '1'}.contains(bare) ||
        (!hasWorktreeMarker && isBareLayout)) {
      throw const UnsupportedGitFormatException(
        'Staging requires a non-bare worktree repository.',
      );
    }
  }

  String _normalizeWorktreePath(String path) {
    final normalized = Platform.isWindows ? path.replaceAll(r'\', '/') : path;
    final components = normalized.split('/');
    if (normalized.isEmpty ||
        normalized.startsWith('/') ||
        normalized.contains('\x00') ||
        (Platform.isWindows && RegExp('^[A-Za-z]:').hasMatch(normalized)) ||
        components.any(
          (component) =>
              component.isEmpty ||
              component == '.' ||
              component == '..' ||
              (Platform.isWindows
                  ? component.toLowerCase() == '.git'
                  : component == '.git'),
        )) {
      throw ArgumentError.value(path, 'path', 'Invalid worktree path.');
    }
    return components.join('/');
  }

  String _absoluteWorktreePath(String relativePath) =>
      '${directory.path}${Platform.pathSeparator}'
      '${relativePath.split('/').join(Platform.pathSeparator)}';

  void _checkNoSymlinkParents(String relativePath) {
    final components = relativePath.split('/');
    var parent = '';
    for (final component in components.take(components.length - 1)) {
      parent = parent.isEmpty ? component : '$parent/$component';
      final type = FileSystemEntity.typeSync(
        _absoluteWorktreePath(parent),
        followLinks: false,
      );
      if (type == FileSystemEntityType.link ||
          (type != FileSystemEntityType.notFound &&
              type != FileSystemEntityType.directory)) {
        throw ArgumentError.value(
          relativePath,
          'path',
          'A path parent is not a real directory.',
        );
      }
      if (type == FileSystemEntityType.notFound) break;
    }
  }

  Future<void> _collectStagedFiles(
    String absoluteDirectory,
    String relativeDirectory,
    Map<String, GitIndexEntry> existingEntries,
    Map<String, GitIndexEntry> stagedEntries,
    bool fileModeEnabled,
    List<_IgnoreRule> ignoreRules,
    Set<String> trackedPaths,
  ) async {
    if (existingEntries[relativeDirectory]?.mode == GitFileMode.gitlink) {
      throw UnsupportedGitFormatException(
        'Staging submodules is not supported: $relativeDirectory',
      );
    }
    await for (final entity in Directory(
      absoluteDirectory,
    ).list(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name == '.git') continue;
      final relativePath = '$relativeDirectory/$name';
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        await _collectStagedFiles(
          entity.path,
          relativePath,
          existingEntries,
          stagedEntries,
          fileModeEnabled,
          [...ignoreRules, ..._readIgnoreRules(relativePath)],
          trackedPaths,
        );
      } else if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        if (!_isIgnored(relativePath, false, ignoreRules) ||
            trackedPaths.contains(relativePath)) {
          stagedEntries[relativePath] = await _stageFile(
            entity.path,
            relativePath,
            type,
            existingEntries[relativePath],
            fileModeEnabled,
          );
        }
      } else if (type != FileSystemEntityType.notFound) {
        throw UnsupportedGitFormatException(
          'Cannot stage $relativePath: unsupported filesystem entry type.',
        );
      }
    }
  }

  Future<GitIndexEntry> _stageFile(
    String absolutePath,
    String relativePath,
    FileSystemEntityType type,
    GitIndexEntry? existing,
    bool fileModeEnabled,
  ) async {
    final isLink = type == FileSystemEntityType.link;
    final content = isLink
        ? utf8.encode(await Link(absolutePath).target())
        : await File(absolutePath).readAsBytes();
    final objectId = await writeObject(GitBlob(content));
    final stat = isLink ? null : File(absolutePath).statSync();
    final mode = _modeForFile(
      isLink: isLink,
      stat: stat,
      existing: existing,
      fileModeEnabled: fileModeEnabled,
    );
    final modified = stat?.modified ?? DateTime.fromMillisecondsSinceEpoch(0);
    final changed = stat?.changed ?? DateTime.fromMillisecondsSinceEpoch(0);
    return GitIndexEntry(
      path: relativePath,
      mode: mode,
      objectId: objectId,
      ctimeSeconds: _epochSeconds(changed),
      ctimeNanoseconds: _epochNanoseconds(changed),
      mtimeSeconds: _epochSeconds(modified),
      mtimeNanoseconds: _epochNanoseconds(modified),
      size: stat?.size ?? content.length,
    );
  }

  Future<List<_IgnoreRule>> _loadIgnoreRules({
    String relativePath = '',
    bool includeTargetDirectory = false,
  }) async {
    final rules = <_IgnoreRule>[];
    final gitDirectory = await _gitDirectoryPath();
    if (gitDirectory != null) {
      rules.addAll(
        _readIgnoreFile(
          '$gitDirectory${Platform.pathSeparator}info'
              '${Platform.pathSeparator}exclude',
          '',
        ),
      );
    }

    rules.addAll(_readIgnoreRules(''));
    if (relativePath.isEmpty) return rules;

    final components = relativePath.split('/');
    final directoryCount = includeTargetDirectory
        ? components.length
        : components.length - 1;
    for (var index = 1; index <= directoryCount; index++) {
      final path = components.take(index).join('/');
      if (path.isNotEmpty) rules.addAll(_readIgnoreRules(path));
    }
    return rules;
  }

  Future<String?> _gitDirectoryPath() async {
    final marker = '${directory.path}${Platform.pathSeparator}.git';
    if (Directory(marker).existsSync()) return Directory(marker).path;
    final markerFile = File(marker);
    if (!markerFile.existsSync()) return null;
    final contents = await markerFile.readAsString();
    final match = RegExp(
      r'^gitdir:\s*(.+?)\s*$',
      multiLine: true,
    ).firstMatch(contents);
    if (match == null) return null;
    final gitDirectoryPath = match.group(1)!;
    final isAbsolute = Platform.isWindows
        ? RegExp(r'^[A-Za-z]:[\\/]').hasMatch(gitDirectoryPath) ||
              gitDirectoryPath.startsWith(r'\\\\')
        : gitDirectoryPath.startsWith('/');
    return isAbsolute
        ? gitDirectoryPath
        : Directory(directory.path).uri.resolve(gitDirectoryPath).toFilePath();
  }

  List<_IgnoreRule> _readIgnoreRules(String relativeDirectory) {
    final path = relativeDirectory.isEmpty
        ? '${directory.path}${Platform.pathSeparator}.gitignore'
        : '${_absoluteWorktreePath(relativeDirectory)}'
              '${Platform.pathSeparator}.gitignore';
    return _readIgnoreFile(path, relativeDirectory);
  }

  List<_IgnoreRule> _readIgnoreFile(String path, String baseDirectory) {
    final file = File(path);
    if (!file.existsSync()) return [];
    final lines = file.readAsLinesSync();
    final rules = <_IgnoreRule>[];
    for (var index = 0; index < lines.length; index++) {
      final rule = _IgnoreRule.parse(lines[index], baseDirectory);
      if (rule != null) rules.add(rule);
    }
    return rules;
  }

  bool _isIgnored(String path, bool isDirectory, List<_IgnoreRule> rules) {
    final components = path.split('/');
    var ignored = false;
    for (var index = 0; index < components.length; index++) {
      final candidate = components.take(index + 1).join('/');
      final candidateIsDirectory = index < components.length - 1 || isDirectory;
      ignored = false;
      for (final rule in rules) {
        if (rule.matches(candidate, candidateIsDirectory)) {
          ignored = !rule.negated;
        }
      }
      if (ignored) return true;
    }
    return false;
  }

  Future<void> _setCheckoutFileMode(String path, GitFileMode mode) async {
    if (Platform.isWindows) return;
    final arguments = <String>[
      if (mode == GitFileMode.executableFile) '755' else '644',
      path,
    ];
    ProcessResult result;
    try {
      result = await Process.run('chmod', arguments);
    } on ProcessException {
      result = await _runChmodFromStandardLocation(arguments, path);
    }
    if (result.exitCode != 0) {
      throw UnsupportedGitFormatException(
        'Could not set checkout permissions for $path: ${result.stderr}',
      );
    }
  }

  Future<ProcessResult> _runChmodFromStandardLocation(
    List<String> arguments,
    String path,
  ) async {
    for (final executable in ['/bin/chmod', '/usr/bin/chmod']) {
      if (!File(executable).existsSync()) continue;
      try {
        return await Process.run(executable, arguments);
      } on ProcessException {
        continue;
      }
    }
    throw UnsupportedGitFormatException(
      'Could not find chmod to set checkout permissions for $path.',
    );
  }

  Future<bool> _fileModeEnabled() async {
    if (Platform.isWindows) return false;
    final value = (await getConfig('core.filemode'))?.toLowerCase();
    if (value == null) return true;
    return !const {'false', 'no', 'off', '0'}.contains(value);
  }

  Future<List<GitIndexEntry>> _headIndexEntries(String path) async {
    final head = await readHead();
    final headId = head.objectId;
    if (headId == null) return [];
    final commit = await requireCommit(headId);
    var tree = await requireTree(commit.treeId);
    final components = path.split('/');
    for (var index = 0; index < components.length; index++) {
      GitTreeEntry? found;
      for (final entry in tree.entries) {
        if (entry.name == components[index]) {
          found = entry;
          break;
        }
      }
      if (found == null) return [];
      final entryPath = components.take(index + 1).join('/');
      final last = index == components.length - 1;
      if (last) {
        if (found.isDirectory) {
          return await _flattenTree(found.objectId, entryPath);
        }
        return [
          GitIndexEntry(
            path: entryPath,
            mode: found.mode,
            objectId: found.objectId,
          ),
        ];
      }
      if (!found.isDirectory) return [];
      tree = await requireTree(found.objectId);
    }
    return [];
  }

  Future<List<GitIndexEntry>> _flattenTree(
    GitObjectId treeId,
    String prefix,
  ) async {
    final tree = await requireTree(treeId);
    final entries = <GitIndexEntry>[];
    for (final entry in tree.entries) {
      final path = prefix.isEmpty ? entry.name : '$prefix/${entry.name}';
      if (entry.isDirectory) {
        entries.addAll(await _flattenTree(entry.objectId, path));
      } else {
        entries.add(
          GitIndexEntry(path: path, mode: entry.mode, objectId: entry.objectId),
        );
      }
    }
    return entries;
  }

  static int _epochSeconds(DateTime value) {
    final seconds = value.millisecondsSinceEpoch ~/ 1000;
    return seconds < 0 ? 0 : seconds;
  }

  static int _epochNanoseconds(DateTime value) {
    final milliseconds = value.millisecondsSinceEpoch;
    return milliseconds < 0 ? 0 : (milliseconds % 1000) * 1000000;
  }

  Future<T?> _readObjectAs<T extends GitObject>(
    GitObjectId id,
    String expectedType,
  ) async {
    final object = await readTypedObject(id);
    if (object == null) return null;
    if (object is T) return object;
    throw GitObjectFormatException(
      'Object $id is not a $expectedType.',
      objectId: id,
    );
  }

  Future<T> _requireObjectAs<T extends GitObject>(
    GitObjectId id,
    String expectedType,
  ) async {
    final object = await _readObjectAs<T>(id, expectedType);
    if (object == null) throw GitObjectNotFoundException(id);
    return object;
  }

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

class _ParsedPatchFile {
  const new({
    required this.oldPath,
    required this.newPath,
    required this.oldContent,
    required this.newContent,
  });

  final List<int>? newContent;
  final String? newPath;
  final List<int>? oldContent;
  final String? oldPath;
}

class _PatchApplication {
  const new({required this.path, required this.content});

  final List<int>? content;
  final String path;
}

class _WorkingTreeEntry {
  const new({
    required this.objectId,
    required this.mode,
    required this.isBinary,
    required this.content,
  });

  final List<int> content;
  final bool isBinary;
  final GitFileMode mode;
  final GitObjectId objectId;
}

class _CheckoutFile {
  const new({required this.entry, required this.blob, this.linkTarget});

  final GitBlob blob;
  final GitIndexEntry entry;
  final String? linkTarget;
}

class _IgnoreRule {
  const new({
    required this.baseDirectory,
    required this.negated,
    required this.directoryOnly,
    required this.anchored,
    required this.hasSlash,
    required this.pattern,
  });

  final String baseDirectory;
  final bool negated;
  final bool directoryOnly;
  final bool anchored;
  final bool hasSlash;
  final RegExp pattern;

  static _IgnoreRule? parse(String line, String baseDirectory) {
    var value = line.trimRight();
    if (value.isEmpty || (value.startsWith('#') && !value.startsWith(r'\#'))) {
      return null;
    }

    var negated = false;
    if (value.startsWith(r'\!')) {
      value = value.substring(1);
    } else if (value.startsWith('!')) {
      negated = true;
      value = value.substring(1);
    }
    if (value.isEmpty) return null;

    final directoryOnly = value.endsWith('/') && !value.endsWith(r'\/');
    if (directoryOnly) value = value.substring(0, value.length - 1);
    final anchored = value.startsWith('/');
    if (anchored) value = value.substring(1);
    if (value.isEmpty) return null;

    final hasSlash = value.contains('/');
    return _IgnoreRule(
      baseDirectory: baseDirectory,
      negated: negated,
      directoryOnly: directoryOnly,
      anchored: anchored,
      hasSlash: hasSlash,
      pattern: RegExp('^${_globToRegExp(value)}\$'),
    );
  }

  bool matches(String path, bool isDirectory) {
    if (directoryOnly && !isDirectory) return false;
    final relativePath = baseDirectory.isEmpty
        ? path
        : path.startsWith('$baseDirectory/')
        ? path.substring(baseDirectory.length + 1)
        : '';
    if (relativePath.isEmpty) return false;
    if (anchored || hasSlash) return pattern.hasMatch(relativePath);
    return relativePath.split('/').any(pattern.hasMatch);
  }

  static String _globToRegExp(String glob) {
    final result = StringBuffer();
    for (var index = 0; index < glob.length; index++) {
      final character = glob[index];
      if (character == r'\' && index + 1 < glob.length) {
        result.write(RegExp.escape(glob[++index]));
      } else if (character == '*') {
        final doubleStar = index + 1 < glob.length && glob[index + 1] == '*';
        if (doubleStar) {
          index++;
          final followedBySlash =
              index + 1 < glob.length && glob[index + 1] == '/';
          if (followedBySlash) {
            index++;
            result.write('(?:.*/)?');
          } else {
            result.write('.*');
          }
        } else {
          result.write('[^/]*');
        }
      } else if (character == '?') {
        result.write('[^/]');
      } else if (character == '[') {
        final end = glob.indexOf(']', index + 1);
        if (end < 0) {
          result.write(r'\[');
        } else {
          var contents = glob.substring(index + 1, end);
          if (contents.startsWith('!')) contents = '^${contents.substring(1)}';
          result.write('[$contents]');
          index = end;
        }
      } else {
        result.write(RegExp.escape(character));
      }
    }
    return result.toString();
  }
}
