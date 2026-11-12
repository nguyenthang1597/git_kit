import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:meta/meta.dart';

/// The kind of file-level change in a [GitDiff].
enum GitDiffChange { added, deleted, modified, typeChanged }

/// One changed path between two repository snapshots.
@immutable
class GitDiffEntry {
  const new({
    required this.path,
    required this.change,
    required this.isBinary,
    this.oldObjectId,
    this.newObjectId,
    this.oldMode,
    this.newMode,
  });

  /// Whether either available blob contains a NUL byte.
  final bool isBinary;

  final GitDiffChange change;
  final GitFileMode? newMode;
  final GitObjectId? newObjectId;
  final GitFileMode? oldMode;
  final GitObjectId? oldObjectId;

  /// Repository-relative path using `/` separators.
  final String path;
}

/// An immutable, path-sorted set of file-level differences.
@immutable
class GitDiff {
  new({required List<GitDiffEntry> entries})
    : entries = List.unmodifiable(entries);

  final List<GitDiffEntry> entries;

  bool get isEmpty => entries.isEmpty;
  bool get isNotEmpty => entries.isNotEmpty;
}
