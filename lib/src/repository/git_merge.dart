import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/index/git_index_entry.dart';
import 'package:meta/meta.dart';

/// A path changed differently on both sides of a planned merge.
@immutable
class GitMergeConflict {
  const new({
    required this.path,
    this.baseEntry,
    this.oursEntry,
    this.theirsEntry,
  });

  final GitIndexEntry? baseEntry;
  final GitIndexEntry? oursEntry;
  final String path;
  final GitIndexEntry? theirsEntry;
}

/// A non-mutating, path-level three-way merge plan.
@immutable
class GitMergeResult {
  new({
    required this.baseCommitId,
    required List<GitIndexEntry> entries,
    required List<GitMergeConflict> conflicts,
  }) : entries = List.unmodifiable(
         <GitIndexEntry>[...entries]..sort((left, right) {
           return left.path.compareTo(right.path);
         }),
       ),
       conflicts = List.unmodifiable(
         <GitMergeConflict>[...conflicts]..sort((left, right) {
           return left.path.compareTo(right.path);
         }),
       );

  /// Entries selected without conflict. Conflict paths are excluded.
  final List<GitIndexEntry> entries;

  final List<GitMergeConflict> conflicts;

  /// Commit whose tree is used as the three-way merge base.
  final GitObjectId baseCommitId;

  bool get hasConflicts => conflicts.isNotEmpty;
  bool get isClean => conflicts.isEmpty;
}
