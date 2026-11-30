import 'dart:io';

import 'package:git_kit/src/repository/git_head.dart';
import 'package:meta/meta.dart';

/// A main or linked worktree associated with a Git repository.
@immutable
class GitWorktree {
  new({
    required Directory directory,
    required Directory gitDirectory,
    required this.isMain,
    this.isBare = false,
    this.head,
    this.isLocked = false,
    this.isPrunable = false,
  }) : directory = directory.absolute,
       gitDirectory = gitDirectory.absolute;

  /// Root directory of the worktree, or the repository directory when [isBare].
  final Directory directory;

  /// Git administrative directory for this worktree (`.git` for the main
  /// worktree, or `.git/worktrees/<name>` for a linked worktree).
  final Directory gitDirectory;

  /// Current HEAD state of this worktree, or `null` when unavailable.
  final GitHead? head;

  /// Whether this entry represents a bare repository without a working tree.
  final bool isBare;

  /// Whether this linked worktree is locked against pruning or removal.
  final bool isLocked;

  /// Whether this is the primary worktree (or bare repository) that owns the
  /// shared Git directory.
  final bool isMain;

  /// Whether this linked worktree's target directory is missing and can be
  /// pruned.
  final bool isPrunable;

  @override
  bool operator ==(Object other) =>
      other is GitWorktree &&
      other.directory.path == directory.path &&
      other.gitDirectory.path == gitDirectory.path &&
      other.isMain == isMain &&
      other.isBare == isBare &&
      other.head == head &&
      other.isLocked == isLocked &&
      other.isPrunable == isPrunable;
  @override
  int get hashCode => Object.hash(
    directory.path,
    gitDirectory.path,
    isMain,
    isBare,
    head,
    isLocked,
    isPrunable,
  );
  @override
  String toString() =>
      'GitWorktree(directory: ${directory.path}, '
      'gitDirectory: ${gitDirectory.path}, isMain: $isMain, '
      'isBare: $isBare, head: $head, isLocked: $isLocked, '
      'isPrunable: $isPrunable)';
}
