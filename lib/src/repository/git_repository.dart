import 'dart:convert';
import 'dart:io';

import 'package:git_kit/src/core/git_file_mode.dart';
import 'package:git_kit/src/core/git_object_id.dart';
import 'package:git_kit/src/core/git_signature.dart';
import 'package:git_kit/src/index/git_index.dart';
import 'package:git_kit/src/index/git_index_entry.dart';
import 'package:git_kit/src/objects/blob.dart';
import 'package:git_kit/src/objects/commit.dart';
import 'package:git_kit/src/objects/git_object.dart';
import 'package:git_kit/src/objects/git_object_type.dart';
import 'package:git_kit/src/objects/tag.dart';
import 'package:git_kit/src/objects/tree.dart';
import 'package:git_kit/src/objects/tree_entry.dart';
import 'package:git_kit/src/repository/dart_git_backend.dart';
import 'package:git_kit/src/repository/git_backend.dart';
import 'package:git_kit/src/repository/git_branch_tracking.dart';
import 'package:git_kit/src/repository/git_diff.dart';
import 'package:git_kit/src/repository/git_exception.dart';
import 'package:git_kit/src/repository/git_head.dart';
import 'package:git_kit/src/repository/git_ignore.dart';
import 'package:git_kit/src/repository/git_io_utils.dart';
import 'package:git_kit/src/repository/git_merge.dart';
import 'package:git_kit/src/repository/git_named_ref.dart';
import 'package:git_kit/src/repository/git_object_parser.dart';
import 'package:git_kit/src/repository/git_patch.dart';
import 'package:git_kit/src/repository/git_reference.dart';
import 'package:git_kit/src/repository/git_remote.dart';
import 'package:git_kit/src/repository/git_remote_config.dart';
import 'package:git_kit/src/repository/git_status.dart';
import 'package:git_kit/src/repository/git_worktree.dart';
import 'package:git_kit/src/repository/native_git_backend.dart';

/// A Git repository with a selectable native-Git or pure-Dart object backend.
class GitRepository {
  new _(this.backend, this.directory);

  /// Creates a repository wrapper around a pre-configured [backend] rooted at
  /// [directory].
  new withBackend({required this.backend, required Directory directory})
    : directory = directory.absolute;

  final GitBackend backend;
  final Directory directory;

  static final _gitDirFilePattern = RegExp(
    r'^gitdir:\s*(.+?)\s*$',
    multiLine: true,
  );
  static final _windowsDrivePrefixPattern = RegExp('^[A-Za-z]:');

  /// Initializes a repository at [directory].
  ///
  /// The pure-Dart backend is the default and does not require the Git
  /// executable. Choose [GitBackendType.native] to delegate object operations
  /// to an installed Git executable. [commandTimeout] optionally bounds each
  /// subprocess invocation when using [GitBackendType.native].
  static Future<GitRepository> init(
    Directory directory, {
    GitBackendType backend = GitBackendType.dart,
    GitHashAlgorithm hashAlgorithm = GitHashAlgorithm.sha1,
    String? initialBranch,
    Duration? commandTimeout,
  }) async {
    final instance = _createBackend(
      directory,
      backend,
      commandTimeout: commandTimeout,
    );
    await instance.initialize(
      hashAlgorithm: hashAlgorithm,
      initialBranch: initialBranch,
    );
    return GitRepository._(instance, directory.absolute);
  }

  /// Opens a repository at [directory] or searches its parent directories.
  ///
  /// Supports standard worktrees with a `.git` directory or `gitdir:` file,
  /// and bare repositories when [directory] is the repository itself.
  /// [commandTimeout] optionally bounds each subprocess invocation when using
  /// [GitBackendType.native].
  static Future<GitRepository> open(
    Directory directory, {
    GitBackendType backend = GitBackendType.dart,
    Duration? commandTimeout,
  }) async {
    var candidate = directory.absolute;
    while (true) {
      if (await _hasRepositoryMarker(candidate)) {
        final instance = _createBackend(
          candidate,
          backend,
          commandTimeout: commandTimeout,
        );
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
        trackedParentDirectories(trackedPaths),
      );
    } else if (type == FileSystemEntityType.file ||
        type == FileSystemEntityType.link) {
      if (!isPathIgnored(relativePath, ignoreRules, isDirectory: false) ||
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
      trackedParentDirectories(trackedPaths),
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
      trackedParentDirectories(trackedPaths),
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

  /// Applies a full-file text patch to the worktree without staging it.
  ///
  /// The patch must use the single-hunk format produced by [GitDiff.toPatch].
  /// File contents are checked against the patch's old side before any file is
  /// changed. [reverse] applies the opposite direction.
  Future<void> applyPatch(String patch, {bool reverse = false}) async {
    await _requireWorktree();
    final patchFiles = parseUnifiedPatch(patch);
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
            !bytesEqual(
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

  /// Returns whether [ancestor] is an ancestor of [descendant] (including when
  /// both IDs refer to the same commit).
  ///
  /// Throws if either ID does not identify an existing commit object.
  Future<bool> isAncestor(GitObjectId ancestor, GitObjectId descendant) async {
    await requireCommit(ancestor);
    final startCommit = await requireCommit(descendant);
    if (ancestor == descendant) return true;
    final visited = <GitObjectId>{descendant};
    final pending = <GitObjectId>[...startCommit.parentIds];
    for (var index = 0; index < pending.length; index++) {
      final id = pending[index];
      if (id == ancestor) return true;
      if (!visited.add(id)) continue;
      final commit = await requireCommit(id);
      pending.addAll(commit.parentIds);
    }
    return false;
  }

  /// Counts unique commits reachable from [from] (or `HEAD` when omitted).
  ///
  /// Returns `0` when [from] is omitted and `HEAD` is unborn. Set
  /// [firstParentOnly] to follow only the first parent of each commit.
  Future<int> commitCount({
    GitObjectId? from,
    bool firstParentOnly = false,
  }) async {
    final startId = from ?? await resolveRef('HEAD');
    if (startId == null) return 0;
    final visited = <GitObjectId>{};
    final pending = <GitObjectId>[startId];
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (!visited.add(id)) continue;
      final commit = await requireCommit(id);
      if (firstParentOnly) {
        if (commit.parentIds.isNotEmpty) {
          pending.add(commit.parentIds.first);
        }
      } else {
        pending.addAll(commit.parentIds);
      }
    }
    return visited.length;
  }

  /// Computes how many commits [local] is ahead of and behind [remote].
  ///
  /// Matches `git rev-list --left-right --count <local>...<remote>` using
  /// exact commit-graph reachability. Throws if either ID is missing or does
  /// not identify a commit.
  Future<GitAheadBehind> commitsAheadBehind(
    GitObjectId local,
    GitObjectId remote,
  ) async {
    await requireCommit(local);
    await requireCommit(remote);
    if (local == remote) return const GitAheadBehind(ahead: 0, behind: 0);
    final localReachable = await _reachableCommits(local);
    final remoteReachable = await _reachableCommits(remote);
    var ahead = 0;
    for (final id in localReachable) {
      if (!remoteReachable.contains(id)) ahead++;
    }
    var behind = 0;
    for (final id in remoteReachable) {
      if (!localReachable.contains(id)) behind++;
    }
    return GitAheadBehind(ahead: ahead, behind: behind);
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

  /// Writes tree objects representing the current stage-0 index entries and
  /// returns the root tree object ID.
  ///
  /// Throws [GitWorktreeConflictException] if the index contains unresolved
  /// merge conflicts (entries with stage greater than `0`).
  Future<GitObjectId> writeIndexTree() async {
    final index = await readIndex();
    final conflicts = <String>{};
    for (final entry in index.entries) {
      if (entry.stage != 0) conflicts.add(entry.path);
    }
    if (conflicts.isNotEmpty) {
      final sorted = conflicts.toList()..sort();
      throw GitWorktreeConflictException(sorted);
    }
    return await _writeTreeFromIndexEntries(index.entries);
  }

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

  /// Reads upstream tracking configuration and divergence counts for local
  /// [branch], or returns `null` when no upstream is configured.
  Future<GitBranchTracking?> branchTracking(String branch) async {
    final branchRef = _namedRef('refs/heads/', branch);
    final remote = await getConfig('branch.$branch.remote');
    final mergeRef = await getConfig('branch.$branch.merge');
    if (remote == null ||
        remote.isEmpty ||
        mergeRef == null ||
        mergeRef.isEmpty) {
      return null;
    }

    final normalizedMergeRef = mergeRef.startsWith('refs/')
        ? mergeRef
        : 'refs/heads/$mergeRef';
    String? trackingRef;
    if (remote == '.') {
      trackingRef = normalizedMergeRef;
    } else {
      for (final configured in await listRemotes()) {
        if (configured.name == remote) {
          trackingRef = _mapTrackingRef(
            normalizedMergeRef,
            configured.fetchRefspecs,
          );
          break;
        }
      }
    }

    final localCommitId = await resolveRef(branchRef);
    final upstreamCommitId = trackingRef == null
        ? null
        : await resolveRef(trackingRef);
    final aheadBehind = localCommitId != null && upstreamCommitId != null
        ? await commitsAheadBehind(localCommitId, upstreamCommitId)
        : null;

    return GitBranchTracking(
      branch: branch,
      remote: remote,
      mergeRef: mergeRef,
      trackingRef: trackingRef,
      localCommitId: localCommitId,
      upstreamCommitId: upstreamCommitId,
      aheadBehind: aheadBehind,
    );
  }

  /// Configures upstream tracking for local [branch] to track [remote] and
  /// [mergeRef] (defaults to `refs/heads/<branch>`).
  ///
  /// Pass `remote: '.'` to track another branch in the local repository.
  /// Throws [GitReferenceNotFoundException] if [branch] does not exist or
  /// [GitRemoteNotFoundException] if [remote] is not configured.
  Future<void> setBranchUpstream(
    String branch, {
    required String remote,
    String? mergeRef,
  }) async {
    final branchRef = _namedRef('refs/heads/', branch);
    if (remote != '.') validateRemoteName(remote);
    final targetMergeRef = mergeRef ?? 'refs/heads/$branch';
    GitReferenceName.validate(targetMergeRef);

    if (await resolveRef(branchRef) == null) {
      throw GitReferenceNotFoundException(branchRef);
    }
    if (remote != '.' && await getRemote(remote) == null) {
      throw GitRemoteNotFoundException(remote);
    }

    await setConfig('branch.$branch.remote', remote);
    await setConfig('branch.$branch.merge', targetMergeRef);
  }

  /// Returns the default branch short name advertised by `refs/remotes/<remote>/HEAD`,
  /// or `null` when that symbolic ref is not present.
  Future<String?> remoteDefaultBranch(String remote) async {
    validateRemoteName(remote);
    final target = await readSymbolicRef('refs/remotes/$remote/HEAD');
    if (target == null) return null;
    final remotePrefix = 'refs/remotes/$remote/';
    if (target.startsWith(remotePrefix)) {
      return target.substring(remotePrefix.length);
    }
    if (target.startsWith('refs/heads/')) {
      return target.substring('refs/heads/'.length);
    }
    return target;
  }

  /// Returns `true` when this repository is a linked (secondary) worktree
  /// created with `git worktree add` rather than the primary repository.
  Future<bool> isSecondaryWorktree() async {
    final layout = await _resolveGitLayout();
    return layout.isSecondary;
  }

  /// Lists the primary worktree (or bare repository) and all linked worktrees
  /// registered under `<commondir>/worktrees`.
  ///
  /// Works identically across both the pure-Dart and native Git backends.
  Future<List<GitWorktree>> listWorktrees() async {
    final layout = await _resolveGitLayout();
    final commonDir = Directory(_canonicalDirectoryPath(layout.commonDir));
    final bareValue = (await getConfig('core.bare'))?.toLowerCase();
    final configuredBare = const {'true', 'yes', 'on', '1'}.contains(bareValue);
    final mainIsBare = layout.isBare || configuredBare;

    final Directory mainDirectory;
    if (mainIsBare) {
      mainDirectory = commonDir;
    } else if (!layout.isSecondary) {
      mainDirectory = Directory(_canonicalDirectoryPath(directory));
    } else {
      final configuredWorktree = await getConfig('core.worktree');
      if (configuredWorktree != null && configuredWorktree.isNotEmpty) {
        mainDirectory = Directory(
          _canonicalDirectoryPath(
            Directory(resolveFilePath(commonDir.path, configuredWorktree)),
          ),
        );
      } else {
        mainDirectory = Directory(_canonicalDirectoryPath(commonDir.parent));
      }
    }

    final worktrees = <GitWorktree>[
      GitWorktree(
        directory: mainDirectory,
        gitDirectory: commonDir,
        isMain: true,
        isBare: mainIsBare,
        head: await _readWorktreeHead(commonDir),
      ),
    ];

    final worktreesDir = Directory(
      '${commonDir.path}${Platform.pathSeparator}worktrees',
    );
    if (!worktreesDir.existsSync()) return worktrees;

    final adminDirs =
        worktreesDir
            .listSync(followLinks: false)
            .whereType<Directory>()
            .toList()
          ..sort((left, right) => left.path.compareTo(right.path));

    for (final adminDir in adminDirs) {
      final gitdirFile = File(
        '${adminDir.path}${Platform.pathSeparator}gitdir',
      );
      if (!gitdirFile.existsSync()) continue;
      final rawGitDir = (await gitdirFile.readAsString()).trim();
      if (rawGitDir.isEmpty) continue;
      final dotGitPath = resolveFilePath(adminDir.path, rawGitDir);
      final worktreeDir = Directory(
        _canonicalDirectoryPath(Directory(File(dotGitPath).parent.path)),
      );
      final isLocked = File('${adminDir.path}${Platform.pathSeparator}locked')
          .existsSync();
      final isPrunable =
          !worktreeDir.existsSync() || !File(dotGitPath).existsSync();
      worktrees.add(
        GitWorktree(
          directory: worktreeDir,
          gitDirectory: Directory(_canonicalDirectoryPath(adminDir)),
          isMain: false,
          head: await _readWorktreeHead(adminDir),
          isLocked: isLocked,
          isPrunable: isPrunable,
        ),
      );
    }

    return worktrees;
  }

  /// Creates a linked worktree at [path] and returns its [GitWorktree] entry.
  ///
  /// Delegates to native Git; throws [GitOperationNotSupportedException] on
  /// the pure-Dart backend.
  Future<GitWorktree> addWorktree(
    Directory path, {
    String? branch,
    GitObjectId? commitId,
    bool createBranch = false,
  }) async {
    await backend.addWorktree(
      path,
      branch: branch,
      commitId: commitId,
      createBranch: createBranch,
    );
    for (final worktree in await listWorktrees()) {
      if (!worktree.isMain && _sameDirectory(worktree.directory, path)) {
        return worktree;
      }
    }
    throw GitRepositoryNotFoundException(path.path);
  }

  /// Removes a linked worktree at [path].
  ///
  /// Set [force] to remove a worktree with uncommitted local modifications.
  /// Delegates to native Git; throws [GitOperationNotSupportedException] on
  /// the pure-Dart backend.
  Future<void> removeWorktree(Directory path, {bool force = false}) =>
      backend.removeWorktree(path, force: force);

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

  Future<GitObjectId> _writeTreeFromIndexEntries(
    List<GitIndexEntry> entries,
  ) async {
    final files = <String, GitIndexEntry>{};
    final subdirectories = <String, List<GitIndexEntry>>{};
    for (final entry in entries) {
      final slash = entry.path.indexOf('/');
      if (slash < 0) {
        files[entry.path] = entry;
      } else {
        final directoryName = entry.path.substring(0, slash);
        final childPath = entry.path.substring(slash + 1);
        subdirectories
            .putIfAbsent(directoryName, () => <GitIndexEntry>[])
            .add(
              GitIndexEntry(
                path: childPath,
                mode: entry.mode,
                objectId: entry.objectId,
              ),
            );
      }
    }

    final treeEntries = <GitTreeEntry>[
      for (final file in files.entries)
        GitTreeEntry(
          name: file.key,
          mode: file.value.mode,
          objectId: file.value.objectId,
        ),
    ];
    for (final directory in subdirectories.entries) {
      if (files.containsKey(directory.key)) {
        throw GitIndexFormatException(
          'Index contains both a file and directory named "${directory.key}".',
        );
      }
      final subtreeId = await _writeTreeFromIndexEntries(directory.value);
      treeEntries.add(
        GitTreeEntry(
          name: directory.key,
          mode: GitFileMode.directory,
          objectId: subtreeId,
        ),
      );
    }
    return await writeObject(GitTree(entries: treeEntries));
  }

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
    List<GitIgnoreRule> ignoreRules,
    Set<String> trackedPaths,
    Set<String> trackedDirectories,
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
        if (isPathIgnored(path, ignoreRules, isDirectory: true) &&
            !trackedDirectories.contains(path)) {
          continue;
        }
        await _collectWorktreeEntries(
          entity.path,
          path,
          indexedEntries,
          worktreeEntries,
          fileModeEnabled,
          [...ignoreRules, ..._readIgnoreRules(path)],
          trackedPaths,
          trackedDirectories,
          hashAlgorithm,
        );
      } else if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        if (!isPathIgnored(path, ignoreRules, isDirectory: false) ||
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
    final distances = <GitObjectId, int>{startCommitId: 0};
    final pending = <GitObjectId>[startCommitId];
    for (var index = 0; index < pending.length; index++) {
      final commitId = pending[index];
      final nextDistance = distances[commitId]! + 1;
      final commit = await requireCommit(commitId);
      for (final parentId in commit.parentIds) {
        if (!distances.containsKey(parentId)) {
          distances[parentId] = nextDistance;
          pending.add(parentId);
        }
      }
    }
    return distances;
  }

  Future<Set<GitObjectId>> _reachableCommits(GitObjectId startCommitId) async {
    final visited = <GitObjectId>{};
    final pending = <GitObjectId>[startCommitId];
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (!visited.add(id)) continue;
      final commit = await requireCommit(id);
      pending.addAll(commit.parentIds);
    }
    return visited;
  }

  static String? _mapTrackingRef(String mergeRef, List<String> fetchRefspecs) {
    for (final rawRefspec in fetchRefspecs) {
      if (rawRefspec.startsWith('^')) continue;
      final spec = rawRefspec.startsWith('+')
          ? rawRefspec.substring(1)
          : rawRefspec;
      final colon = spec.indexOf(':');
      if (colon <= 0 || colon == spec.length - 1) continue;
      final source = spec.substring(0, colon);
      final destination = spec.substring(colon + 1);
      if (source.isEmpty || destination.isEmpty) continue;

      String? candidate;
      if (!source.contains('*') && !destination.contains('*')) {
        if (source == mergeRef) candidate = destination;
      } else {
        final srcStar = source.indexOf('*');
        final dstStar = destination.indexOf('*');
        if (srcStar >= 0 &&
            dstStar >= 0 &&
            source.indexOf('*', srcStar + 1) < 0 &&
            destination.indexOf('*', dstStar + 1) < 0) {
          final srcPrefix = source.substring(0, srcStar);
          final srcSuffix = source.substring(srcStar + 1);
          if (mergeRef.startsWith(srcPrefix) &&
              mergeRef.endsWith(srcSuffix) &&
              mergeRef.length >= srcPrefix.length + srcSuffix.length) {
            final matched = mergeRef.substring(
              srcPrefix.length,
              mergeRef.length - srcSuffix.length,
            );
            candidate =
                '${destination.substring(0, dstStar)}$matched'
                '${destination.substring(dstStar + 1)}';
          }
        }
      }

      if (candidate != null) {
        try {
          GitReferenceName.validate(candidate);
          return candidate;
        } on GitReferenceFormatException {
          continue;
        }
      }
    }
    return null;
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

  static bool _containsNul(List<int> content) => content.contains(0);
  static Map<String, String> _detectStagedRenames(
    Map<String, GitStatusChange> changes,
    Map<String, GitIndexEntry> headEntries,
    Map<String, GitIndexEntry> indexedEntries,
  ) {
    final deletedByKey = <(GitObjectId, GitFileMode), List<String>>{};
    final added = <String>[];
    for (final entry in changes.entries) {
      if (entry.value == GitStatusChange.deleted) {
        final oldEntry = headEntries[entry.key]!;
        deletedByKey
            .putIfAbsent((oldEntry.objectId, oldEntry.mode), () => <String>[])
            .add(entry.key);
      } else if (entry.value == GitStatusChange.added) {
        added.add(entry.key);
      }
    }

    final matches = <String, String>{};
    for (final newPath in added) {
      final newEntry = indexedEntries[newPath]!;
      final candidates = deletedByKey[(newEntry.objectId, newEntry.mode)];
      if (candidates != null && candidates.length == 1) {
        matches[newPath] = candidates.single;
      }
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
        (Platform.isWindows &&
            _windowsDrivePrefixPattern.hasMatch(normalized)) ||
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
    List<GitIgnoreRule> ignoreRules,
    Set<String> trackedPaths,
    Set<String> trackedDirectories,
  ) async {
    if (existingEntries[relativeDirectory]?.mode == GitFileMode.gitlink) {
      throw UnsupportedGitFormatException(
        'Staging submodules is not supported: $relativeDirectory',
      );
    }
    if (isPathIgnored(relativeDirectory, ignoreRules, isDirectory: true) &&
        !trackedDirectories.contains(relativeDirectory)) {
      return;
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
          trackedDirectories,
        );
      } else if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        if (!isPathIgnored(relativePath, ignoreRules, isDirectory: false) ||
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

  Future<List<GitIgnoreRule>> _loadIgnoreRules({
    String relativePath = '',
    bool includeTargetDirectory = false,
  }) async {
    final rules = <GitIgnoreRule>[];
    final gitDirectory = await _gitDirectoryPath();
    if (gitDirectory != null) {
      rules.addAll(
        readIgnoreFile(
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
    var prefix = '';
    for (var index = 0; index < directoryCount; index++) {
      prefix = index == 0 ? components[index] : '$prefix/${components[index]}';
      if (prefix.isNotEmpty) rules.addAll(_readIgnoreRules(prefix));
    }
    return rules;
  }

  Future<String?> _gitDirectoryPath() async {
    final marker = '${directory.path}${Platform.pathSeparator}.git';
    if (Directory(marker).existsSync()) {
      return normalizeFilePath(Directory(marker).absolute.path);
    }
    final markerFile = File(marker);
    if (!markerFile.existsSync()) return null;
    final contents = await markerFile.readAsString();
    final match = _gitDirFilePattern.firstMatch(contents);
    if (match == null) return null;
    return resolveFilePath(directory.absolute.path, match.group(1)!);
  }

  Future<_ResolvedGitLayout> _resolveGitLayout() async {
    final marker = '${directory.path}${Platform.pathSeparator}.git';
    if (Directory(marker).existsSync()) {
      final gitDir = Directory(
        normalizeFilePath(Directory(marker).absolute.path),
      );
      return _ResolvedGitLayout(
        gitDir: gitDir,
        commonDir: gitDir,
        isSecondary: false,
        isBare: false,
      );
    }
    final markerFile = File(marker);
    if (markerFile.existsSync()) {
      final contents = await markerFile.readAsString();
      final match = _gitDirFilePattern.firstMatch(contents);
      if (match == null) {
        throw GitRepositoryNotFoundException(directory.path);
      }
      final gitDir = Directory(
        resolveFilePath(directory.absolute.path, match.group(1)!),
      );
      final commonDirFile = File(
        '${gitDir.path}${Platform.pathSeparator}commondir',
      );
      if (commonDirFile.existsSync()) {
        final rawCommon = (await commonDirFile.readAsString()).trim();
        final commonDir = Directory(resolveFilePath(gitDir.path, rawCommon));
        return _ResolvedGitLayout(
          gitDir: gitDir,
          commonDir: commonDir,
          isSecondary: true,
          isBare: false,
        );
      }
      return _ResolvedGitLayout(
        gitDir: gitDir,
        commonDir: gitDir,
        isSecondary: false,
        isBare: false,
      );
    }
    final bareDir = Directory(normalizeFilePath(directory.absolute.path));
    if (File('${bareDir.path}${Platform.pathSeparator}HEAD').existsSync() &&
        Directory('${bareDir.path}${Platform.pathSeparator}objects')
            .existsSync()) {
      return _ResolvedGitLayout(
        gitDir: bareDir,
        commonDir: bareDir,
        isSecondary: false,
        isBare: true,
      );
    }
    throw GitRepositoryNotFoundException(directory.path);
  }

  Future<GitHead?> _readWorktreeHead(Directory worktreeGitDirectory) async {
    final headFile = File(
      '${worktreeGitDirectory.path}${Platform.pathSeparator}HEAD',
    );
    if (!headFile.existsSync()) return null;
    final content = (await headFile.readAsString()).trim();
    if (content.startsWith('ref:')) {
      final target = content.substring(4).trim();
      if (target.isEmpty) return null;
      if (target != 'HEAD') GitReferenceName.validate(target);
      return GitHead(target: target, objectId: await resolveRef(target));
    }
    try {
      final id = GitObjectId.parse(content, algorithm: await hashAlgorithm);
      return GitHead(target: null, objectId: id);
    } on FormatException {
      return null;
    }
  }

  static bool _sameDirectory(Directory left, Directory right) {
    final leftPath = _canonicalDirectoryPath(left);
    final rightPath = _canonicalDirectoryPath(right);
    return Platform.isWindows
        ? leftPath.toLowerCase() == rightPath.toLowerCase()
        : leftPath == rightPath;
  }

  static String _canonicalDirectoryPath(Directory directory) {
    try {
      return normalizeFilePath(directory.resolveSymbolicLinksSync());
    } on FileSystemException {
      return normalizeFilePath(directory.absolute.path);
    }
  }

  List<GitIgnoreRule> _readIgnoreRules(String relativeDirectory) {
    final path = relativeDirectory.isEmpty
        ? '${directory.path}${Platform.pathSeparator}.gitignore'
        : '${_absoluteWorktreePath(relativeDirectory)}'
              '${Platform.pathSeparator}.gitignore';
    return readIgnoreFile(path, relativeDirectory);
  }

  Future<void> _setCheckoutFileMode(String path, GitFileMode mode) async {
    if (Platform.isWindows) return;
    final arguments = <String>[
      if (mode == GitFileMode.executableFile) '755' else '644',
      '--',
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

  static GitBackend _createBackend(
    Directory directory,
    GitBackendType type, {
    Duration? commandTimeout,
  }) {
    return switch (type) {
      GitBackendType.dart => DartGitBackend(directory: directory),
      GitBackendType.native => NativeGitBackend(
        directory: directory,
        commandTimeout: commandTimeout,
      ),
    };
  }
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

class _ResolvedGitLayout {
  const new({
    required this.gitDir,
    required this.commonDir,
    required this.isSecondary,
    required this.isBare,
  });

  final Directory commonDir;
  final Directory gitDir;
  final bool isBare;
  final bool isSecondary;
}
