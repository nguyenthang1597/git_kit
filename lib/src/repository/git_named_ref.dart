import 'package:dart_git/src/core/git_object_id.dart';
import 'package:meta/meta.dart';

/// A named branch or tag and the object ID stored in its ref.
///
/// [name] is short (for example, `main` or `releases/v1`). For annotated tags,
/// [id] identifies the tag object, not the object the tag ultimately targets.
@immutable
class GitNamedRef {
  const new({required this.name, required this.id});

  final GitObjectId id;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is GitNamedRef && other.name == name && other.id == id;

  @override
  int get hashCode => Object.hash(name, id);
}
