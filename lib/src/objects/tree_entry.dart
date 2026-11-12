import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';

class GitTreeEntry {
  const new({required this.name, required this.mode, required this.objectId});

  final GitFileMode mode;
  final String name;
  final GitObjectId objectId;

  bool get isDirectory => mode == GitFileMode.directory;
}
