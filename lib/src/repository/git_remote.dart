import 'package:meta/meta.dart';

/// A configured Git remote from the repository's local configuration.
@immutable
class GitRemote {
  new({
    required this.name,
    required this.url,
    this.pushUrl,
    List<String> fetchRefspecs = const [],
  }) : fetchRefspecs = List.unmodifiable(fetchRefspecs);

  /// Remote name (for example, `origin` or `upstream`).
  final String name;

  /// Primary fetch and default push URL (`remote.<name>.url`), or `null` if
  /// the remote section does not define a `url`.
  final String? url;

  /// Optional push URL override (`remote.<name>.pushurl`).
  final String? pushUrl;

  /// Configured fetch refspecs (`remote.<name>.fetch`).
  final List<String> fetchRefspecs;

  /// Effective push URL: [pushUrl] when configured, otherwise [url].
  String? get effectivePushUrl => pushUrl ?? url;

  @override
  bool operator ==(Object other) =>
      other is GitRemote &&
      other.name == name &&
      other.url == url &&
      other.pushUrl == pushUrl &&
      _listEquals(other.fetchRefspecs, fetchRefspecs);

  @override
  int get hashCode =>
      Object.hash(name, url, pushUrl, Object.hashAll(fetchRefspecs));

  @override
  String toString() =>
      'GitRemote(name: $name, url: $url, pushUrl: $pushUrl, '
      'fetchRefspecs: $fetchRefspecs)';

  static bool _listEquals(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }
}
