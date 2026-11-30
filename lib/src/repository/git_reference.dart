import 'dart:io';

import 'package:git_kit/src/core/git_object_id.dart';
import 'package:git_kit/src/repository/git_exception.dart';

/// Validates fully qualified Git ref names and centralizes loose-ref rules.
abstract final class GitReferenceName {
  static void validate(String name) {
    if (!name.startsWith('refs/') ||
        name.length == 'refs/'.length ||
        name.startsWith('/') ||
        name.endsWith('/') ||
        name.endsWith('.') ||
        name.contains('//') ||
        name.contains('..') ||
        name.contains('@{') ||
        name == '@') {
      throw GitReferenceFormatException(name, 'Invalid Git reference name.');
    }

    const forbiddenCharacters = ' ~^:?*[';
    for (final codeUnit in name.codeUnits) {
      if (codeUnit < 0x20 ||
          codeUnit == 0x7f ||
          codeUnit == 0x5c ||
          forbiddenCharacters.contains(String.fromCharCode(codeUnit))) {
        throw GitReferenceFormatException(name, 'Invalid Git reference name.');
      }
    }

    for (final component in name.split('/')) {
      if (component.isEmpty ||
          component.startsWith('.') ||
          component.endsWith('.lock')) {
        throw GitReferenceFormatException(name, 'Invalid Git reference name.');
      }
    }
  }
}

/// Validates a short local branch name (for example, `main` or `topic/fix`).
void validateBranchName(String name) {
  if (name.startsWith('-') || name == 'HEAD') {
    throw GitReferenceFormatException(
      'refs/heads/$name',
      'Invalid Git branch name.',
    );
  }
  GitReferenceName.validate('refs/heads/$name');
}

/// Writes a ref value using the pure-Dart backend's Git-compatible lock file.
Future<T> withLooseReferenceLock<T>({
  required String name,
  required File referenceFile,
  required Future<T> Function(File lockFile) action,
}) async {
  final lockFile = File('${referenceFile.path}.lock');
  try {
    await lockFile.create(exclusive: true);
  } on FileSystemException catch (error) {
    throw GitReferenceConflictException(
      name,
      'Unable to acquire the ref lock: ${error.message}',
    );
  }

  try {
    return await action(lockFile);
  } finally {
    if (lockFile.existsSync()) await lockFile.delete();
  }
}

/// Checks that [id] uses the repository's configured hash algorithm.
void requireRefIdAlgorithm(GitObjectId id, GitHashAlgorithm algorithm) {
  if (id.algorithm != algorithm) {
    throw UnsupportedGitFormatException(
      'Reference object IDs must use ${algorithm.gitName}.',
    );
  }
}
