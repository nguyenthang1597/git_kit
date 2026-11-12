import 'package:dart_git/src/core/git_object_id.dart';

/// The symbolic or detached state of a repository's HEAD.
class GitHead {
  const new({required this.target, required this.objectId});

  /// Symbolic ref target, or `null` when HEAD is detached.
  final String? target;

  /// Resolved object ID, or `null` for an unborn symbolic branch.
  final GitObjectId? objectId;

  bool get isDetached => target == null;

  bool get isUnborn => target != null && objectId == null;
}
