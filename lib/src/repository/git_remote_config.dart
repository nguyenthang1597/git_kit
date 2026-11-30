import 'package:dart_git/src/repository/git_exception.dart';
import 'package:dart_git/src/repository/git_reference.dart';
import 'package:dart_git/src/repository/git_remote.dart';

/// Returns Git's default fetch refspec for [name].
String defaultRemoteFetchRefspec(String name) =>
    '+refs/heads/*:refs/remotes/$name/*';

/// Validates a configured Git remote name.
void validateRemoteName(String name) {
  if (name.isEmpty ||
      name.startsWith('-') ||
      name == '@' ||
      name.contains('\x00') ||
      name.contains('\n') ||
      name.contains('\r')) {
    throw ArgumentError.value(name, 'name', 'Invalid Git remote name.');
  }
  try {
    GitReferenceName.validate('refs/remotes/$name');
    GitReferenceName.validate('refs/remotes/$name/HEAD');
  } on GitReferenceFormatException {
    throw ArgumentError.value(name, 'name', 'Invalid Git remote name.');
  }
}

/// Validates a remote URL value stored in Git configuration.
void validateRemoteUrl(String url, {String argumentName = 'url'}) {
  if (url.trim().isEmpty ||
      url.contains('\x00') ||
      url.contains('\n') ||
      url.contains('\r')) {
    throw ArgumentError.value(url, argumentName, 'Invalid Git remote URL.');
  }
}

/// Validates a remote name or URL passed to transport operations.
void validateRemoteTarget(String remote) {
  if (remote.trim().isEmpty ||
      remote.startsWith('-') ||
      remote.contains('\x00') ||
      remote.contains('\n') ||
      remote.contains('\r')) {
    throw ArgumentError.value(remote, 'remote', 'Invalid Git remote target.');
  }
}

/// Validates a fetch or push refspec.
void validateRefspec(String refspec, {String argumentName = 'refspecs'}) {
  if (refspec.trim().isEmpty ||
      refspec.startsWith('-') ||
      refspec.contains('\x00') ||
      refspec.contains('\n') ||
      refspec.contains('\r')) {
    throw ArgumentError.value(refspec, argumentName, 'Invalid Git refspec.');
  }
}

/// Builds sorted [GitRemote] models from grouped `remote.<name>.*` config keys.
List<GitRemote> buildRemotesFromConfig(
  Map<String, Map<String, List<String>>> entriesByRemote,
) {
  final names = entriesByRemote.keys.toList()..sort();
  return [
    for (final name in names)
      GitRemote(
        name: name,
        url: _firstOrNull(entriesByRemote[name]?['url']),
        pushUrl: _firstOrNull(entriesByRemote[name]?['pushurl']),
        fetchRefspecs: entriesByRemote[name]?['fetch'] ?? const [],
      ),
  ];
}

String? _firstOrNull(List<String>? values) =>
    values == null || values.isEmpty ? null : values.first;
