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

/// Raised when an object or repository data is malformed or corrupt.
final class GitObjectFormatException extends GitException {
  const new(super.message, {this.cause, this.objectId});

  final Object? cause;
  final GitObjectId? objectId;
}

/// Raised when invoking the native `git` executable fails.
final class GitProcessException extends GitException {
  new({
    required List<String> arguments,
    required this.exitCode,
    required this.stderr,
    this.cause,
  }) : arguments = List.unmodifiable(arguments),
       super(_message(arguments, exitCode, stderr, cause));

  final List<String> arguments;
  final Object? cause;
  final int exitCode;
  final String stderr;

  static String _message(
    List<String> arguments,
    int exitCode,
    String stderr,
    Object? cause,
  ) {
    final command = ['git', ...arguments].join(' ');
    final details = stderr.trim().isNotEmpty
        ? stderr.trim()
        : cause?.toString();
    return details == null || details.isEmpty
        ? 'Command "$command" failed with exit code $exitCode.'
        : 'Command "$command" failed with exit code $exitCode: $details';
  }
}
