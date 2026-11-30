import 'package:dart_git/src/core/git_object_id.dart';

/// Base class for errors raised by repository operations.
sealed class GitException implements Exception {
  const new(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Raised when no supported repository is found at a path or its ancestors.
final class GitRepositoryNotFoundException extends GitException {
  const new(this.path) : super('No Git repository found at or above "$path".');

  final String path;
}

/// Raised when a caller requires an object absent from the object database.
final class GitObjectNotFoundException extends GitException {
  new(this.id) : super('Git object $id was not found.');

  final GitObjectId id;
}

/// Raised when a repository or object format is not supported by this library.
final class UnsupportedGitFormatException extends GitException {
  const new(super.message);
}

/// Raised when an operation is unavailable in the selected backend.
final class GitOperationNotSupportedException extends GitException {
  const new(this.operation)
    : super('The "$operation" operation requires the native Git backend.');

  final String operation;
}

/// Raised when an object or repository data is malformed or corrupt.
final class GitObjectFormatException extends GitException {
  const new(super.message, {this.cause, this.objectId});

  final Object? cause;
  final GitObjectId? objectId;
}

/// Raised when a Git index is malformed or cannot be represented.
final class GitIndexFormatException extends GitException {
  const new(super.message);
}

/// Raised when checkout or reset would overwrite local worktree changes.
final class GitWorktreeConflictException extends GitException {
  new(List<String> paths)
    : paths = List.unmodifiable(paths),
      super('Refusing to overwrite local changes: ${paths.join(', ')}');

  final List<String> paths;
}

/// Raised when another writer holds the repository index lock.
final class GitIndexLockException extends GitException {
  const new(this.path, super.message);

  final String path;
}

/// Raised when a reference name is invalid or its loose data is malformed.
final class GitReferenceFormatException extends GitException {
  const new(this.reference, super.message);

  final String reference;
}

/// Raised when a reference operation cannot proceed because of its current
/// state.
final class GitReferenceConflictException extends GitException {
  const new(this.reference, super.message);

  final String reference;
}

/// Raised when an operation requires a reference that does not exist.
final class GitReferenceNotFoundException extends GitException {
  const new(this.reference)
    : super('Git reference "$reference" was not found.');

  final String reference;
}

/// Raised when an operation requires a remote that is not configured.
final class GitRemoteNotFoundException extends GitException {
  const new(this.remote) : super('Git remote "$remote" was not found.');

  final String remote;
}

/// Raised when a remote configuration operation conflicts with existing state.
final class GitRemoteConflictException extends GitException {
  const new(this.remote, super.message);

  final String remote;
}

/// Raised when invoking the native `git` executable fails.
final class GitProcessException extends GitException {
  new({
    required List<String> arguments,
    required this.exitCode,
    required this.stderr,
    this.cause,
    this.timedOut = false,
  }) : arguments = List.unmodifiable(arguments),
       super(_message(arguments, exitCode, stderr, cause, timedOut));

  final List<String> arguments;
  final Object? cause;
  final int exitCode;
  final String stderr;
  final bool timedOut;

  static String _message(
    List<String> arguments,
    int exitCode,
    String stderr,
    Object? cause,
    bool timedOut,
  ) {
    final command = ['git', ...arguments].join(' ');
    final details = stderr.trim().isNotEmpty
        ? stderr.trim()
        : cause?.toString();
    if (timedOut) {
      return details == null || details.isEmpty
          ? 'Command "$command" timed out.'
          : 'Command "$command" timed out: $details';
    }
    return details == null || details.isEmpty
        ? 'Command "$command" failed with exit code $exitCode.'
        : 'Command "$command" failed with exit code $exitCode: $details';
  }
}
