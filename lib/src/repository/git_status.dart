import 'package:meta/meta.dart';

/// The kind of change observed between HEAD, the index, or the worktree.
enum GitStatusChange {
  added,
  modified,
  deleted,
  renamed,
  typeChanged,
  untracked,
  conflicted,
}

/// The staged and unstaged changes for one repository-relative path.
@immutable
class GitStatusEntry {
  const new({required this.path, this.staged, this.unstaged, this.oldPath});

  /// Original path when [staged] is [GitStatusChange.renamed].
  final String? oldPath;

  final String path;
  final GitStatusChange? staged;
  final GitStatusChange? unstaged;

  bool get isUntracked => unstaged == GitStatusChange.untracked;
}

/// A read-only comparison of HEAD, the index, and the working tree.
@immutable
class GitStatus {
  new({required List<GitStatusEntry> entries})
    : entries = List.unmodifiable(entries);

  final List<GitStatusEntry> entries;

  bool get hasStagedChanges => entries.any((entry) => entry.staged != null);
  bool get hasUnstagedChanges => entries.any((entry) => entry.unstaged != null);
  bool get isClean => entries.isEmpty;
}
