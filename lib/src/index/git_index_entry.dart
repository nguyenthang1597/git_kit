import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:meta/meta.dart';

/// One staged path in a Git index, including its cached filesystem metadata.
@immutable
class GitIndexEntry {
  const new({
    required this.path,
    required this.mode,
    required this.objectId,
    this.ctimeSeconds = 0,
    this.ctimeNanoseconds = 0,
    this.mtimeSeconds = 0,
    this.mtimeNanoseconds = 0,
    this.device = 0,
    this.inode = 0,
    this.uid = 0,
    this.gid = 0,
    this.size = 0,
    this.stage = 0,
    this.assumeValid = false,
    this.extendedFlags = 0,
    this.hasExtendedFlags = false,
  });

  final bool assumeValid;
  final int ctimeNanoseconds;
  final int ctimeSeconds;
  final int device;
  final int extendedFlags;
  final int gid;
  final bool hasExtendedFlags;
  final int inode;
  final GitFileMode mode;
  final GitObjectId objectId;
  final String path;
  final int size;
  final int stage;
  final int uid;
  final int mtimeNanoseconds;
  final int mtimeSeconds;
}
