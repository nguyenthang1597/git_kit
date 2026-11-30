import 'package:git_kit/src/core/git_object_id.dart';
import 'package:meta/meta.dart';

/// The symbolic or detached state of a repository's HEAD.
@immutable
class GitHead {
  const new({required this.target, required this.objectId});

  /// Resolved object ID, or `null` for an unborn symbolic branch.
  final GitObjectId? objectId;

  /// Symbolic ref target, or `null` when HEAD is detached.
  final String? target;

  @override
  bool operator ==(Object other) =>
      other is GitHead && other.target == target && other.objectId == objectId;
  @override
  int get hashCode => Object.hash(target, objectId);
  @override
  String toString() => 'GitHead(target: $target, objectId: $objectId)';

  bool get isDetached => target == null;
  bool get isUnborn => target != null && objectId == null;
}
