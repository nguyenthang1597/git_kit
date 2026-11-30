import 'dart:convert';

import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:meta/meta.dart';

/// The kind of file-level change in a [GitDiff].
enum GitDiffChange { added, deleted, modified, typeChanged }

/// One changed path between two repository snapshots.
@immutable
class GitDiffEntry {
  new({
    required this.path,
    required this.change,
    required this.isBinary,
    this.oldObjectId,
    this.newObjectId,
    this.oldMode,
    this.newMode,
    List<int>? oldContent,
    List<int>? newContent,
  }) : oldContent = oldContent == null ? null : List.unmodifiable(oldContent),
       newContent = newContent == null ? null : List.unmodifiable(newContent);

  /// Whether either available blob contains a NUL byte.
  final bool isBinary;

  final GitDiffChange change;

  /// The new file bytes, or `null` when the path is deleted or a gitlink.
  final List<int>? newContent;
  final GitFileMode? newMode;
  final GitObjectId? newObjectId;

  /// The old file bytes, or `null` when the path is added or a gitlink.
  final List<int>? oldContent;
  final GitFileMode? oldMode;
  final GitObjectId? oldObjectId;

  /// Repository-relative path using `/` separators.
  final String path;
}

/// An immutable, path-sorted set of file-level differences.
@immutable
class GitDiff {
  new({required List<GitDiffEntry> entries})
    : entries = List.unmodifiable(
        <GitDiffEntry>[...entries]
          ..sort((left, right) => left.path.compareTo(right.path)),
      );

  final List<GitDiffEntry> entries;

  /// Serializes text file changes as full-file unified hunks.
  ///
  /// Binary content, non-regular file modes, mode changes, and paths containing
  /// control characters are not representable by this initial patch format.
  String toPatch() {
    final patch = StringBuffer();
    for (final entry in entries) {
      if (entry.isBinary ||
          (entry.oldMode != null && entry.oldMode != GitFileMode.regularFile) ||
          (entry.newMode != null && entry.newMode != GitFileMode.regularFile) ||
          (entry.oldMode != null &&
              entry.newMode != null &&
              entry.oldMode != entry.newMode)) {
        throw UnsupportedError(
          'Cannot generate a text patch for ${entry.path}.',
        );
      }
      if (entry.path.contains('\n') ||
          entry.path.contains('\r') ||
          entry.path.contains('\t')) {
        throw UnsupportedError(
          'Patch paths cannot contain control characters: ${entry.path}',
        );
      }

      final oldContent = entry.oldContent;
      final newContent = entry.newContent;
      if (oldContent == null && newContent == null) {
        throw UnsupportedError(
          'Patch content is unavailable for ${entry.path}.',
        );
      }
      final oldText = oldContent == null
          ? null
          : _decodeText(entry.path, oldContent);
      final newText = newContent == null
          ? null
          : _decodeText(entry.path, newContent);
      final oldLines = _PatchText.fromText(oldText);
      final newLines = _PatchText.fromText(newText);
      final oldPath = oldContent == null ? '/dev/null' : 'a/${entry.path}';
      final newPath = newContent == null ? '/dev/null' : 'b/${entry.path}';
      patch
        ..write('--- $oldPath\n')
        ..write('+++ $newPath\n')
        ..write(
          '@@ -${oldLines.start},${oldLines.lines.length} '
          '+${newLines.start},${newLines.lines.length} @@\n',
        );
      for (var index = 0; index < oldLines.lines.length; index++) {
        final line = oldLines.lines[index];
        patch.write('-$line\n');
        if (!oldLines.hasFinalNewline && index == oldLines.lines.length - 1) {
          patch.write('\\ No newline at end of file\n');
        }
      }
      for (var index = 0; index < newLines.lines.length; index++) {
        final line = newLines.lines[index];
        patch.write('+$line\n');
        if (!newLines.hasFinalNewline && index == newLines.lines.length - 1) {
          patch.write('\\ No newline at end of file\n');
        }
      }
    }
    return patch.toString();
  }

  bool get isEmpty => entries.isEmpty;
  bool get isNotEmpty => entries.isNotEmpty;

  static String _decodeText(String path, List<int> content) {
    try {
      return utf8.decode(content);
    } on FormatException {
      throw UnsupportedError('Patch content for $path is not valid UTF-8.');
    }
  }
}

class _PatchText {
  const new({required this.lines, required this.hasFinalNewline});

  factory fromText(String? text) {
    if (text == null || text.isEmpty) {
      return const _PatchText(lines: [], hasFinalNewline: false);
    }
    final hasFinalNewline = text.endsWith('\n');
    final lines = text.split('\n');
    if (hasFinalNewline) lines.removeLast();
    return _PatchText(lines: lines, hasFinalNewline: hasFinalNewline);
  }

  final bool hasFinalNewline;
  final List<String> lines;

  int get start => lines.isEmpty ? 0 : 1;
}
