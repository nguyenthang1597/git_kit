import 'package:git_kit/src/core/git_object_id.dart';
import 'package:meta/meta.dart';

/// Commit divergence counts between a local commit and another commit
/// (typically an upstream tracking branch).
@immutable
class GitAheadBehind {
  const new({required this.ahead, required this.behind});

  /// Number of commits reachable from the local side but not the remote side.
  final int ahead;

  /// Number of commits reachable from the remote side but not the local side.
  final int behind;

  @override
  bool operator ==(Object other) =>
      other is GitAheadBehind && other.ahead == ahead && other.behind == behind;
  @override
  int get hashCode => Object.hash(ahead, behind);
  @override
  String toString() => 'GitAheadBehind(ahead: $ahead, behind: $behind)';

  /// Whether both sides contain the exact same set of reachable commits.
  bool get isUpToDate => ahead == 0 && behind == 0;
}

/// Upstream tracking configuration and divergence state for a local branch.
@immutable
class GitBranchTracking {
  const new({
    required this.branch,
    required this.remote,
    required this.mergeRef,
    this.trackingRef,
    this.localCommitId,
    this.upstreamCommitId,
    this.aheadBehind,
  });

  /// Commit divergence between [localCommitId] and [upstreamCommitId], or
  /// `null` when either side cannot be resolved to a commit.
  final GitAheadBehind? aheadBehind;

  /// Local short branch name (for example, `main`).
  final String branch;

  /// Current commit ID of `refs/heads/<branch>`, or `null` if unborn/absent.
  final GitObjectId? localCommitId;

  /// Configured upstream ref (`branch.<branch>.merge`), for example
  /// `refs/heads/main`.
  final String mergeRef;

  /// Configured remote name (`branch.<branch>.remote`), or `.` for a local
  /// repository upstream.
  final String remote;

  /// Local tracking ref mapped via the remote's fetch refspecs (for example,
  /// `refs/remotes/origin/main`), or `null` when no fetch refspec matches.
  final String? trackingRef;

  /// Current commit ID of [trackingRef], or `null` if [trackingRef] is `null`
  /// or does not yet exist locally.
  final GitObjectId? upstreamCommitId;

  @override
  bool operator ==(Object other) =>
      other is GitBranchTracking &&
      other.branch == branch &&
      other.remote == remote &&
      other.mergeRef == mergeRef &&
      other.trackingRef == trackingRef &&
      other.localCommitId == localCommitId &&
      other.upstreamCommitId == upstreamCommitId &&
      other.aheadBehind == aheadBehind;
  @override
  int get hashCode => Object.hash(
    branch,
    remote,
    mergeRef,
    trackingRef,
    localCommitId,
    upstreamCommitId,
    aheadBehind,
  );
  @override
  String toString() =>
      'GitBranchTracking(branch: $branch, remote: $remote, '
      'mergeRef: $mergeRef, trackingRef: $trackingRef, '
      'localCommitId: $localCommitId, upstreamCommitId: $upstreamCommitId, '
      'aheadBehind: $aheadBehind)';
}
