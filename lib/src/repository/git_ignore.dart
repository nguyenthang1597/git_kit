import 'dart:io';

/// A parsed `.gitignore` or `.git/info/exclude` rule scoped to [baseDirectory].
final class GitIgnoreRule {
  const new({
    required this.baseDirectory,
    required this.negated,
    required this.directoryOnly,
    required this.anchored,
    required this.hasSlash,
    required this.pattern,
  });

  final bool anchored;
  final String baseDirectory;
  final bool directoryOnly;
  final bool hasSlash;
  final bool negated;
  final RegExp pattern;

  static GitIgnoreRule? parse(String line, String baseDirectory) {
    var value = line.trimRight();
    if (value.isEmpty || (value.startsWith('#') && !value.startsWith(r'\#'))) {
      return null;
    }

    var negated = false;
    if (value.startsWith(r'\!')) {
      value = value.substring(1);
    } else if (value.startsWith('!')) {
      negated = true;
      value = value.substring(1);
    }
    if (value.isEmpty) return null;

    final directoryOnly = value.endsWith('/') && !value.endsWith(r'\/');
    if (directoryOnly) value = value.substring(0, value.length - 1);
    final anchored = value.startsWith('/');
    if (anchored) value = value.substring(1);
    if (value.isEmpty) return null;

    final hasSlash = value.contains('/');
    return GitIgnoreRule(
      baseDirectory: baseDirectory,
      negated: negated,
      directoryOnly: directoryOnly,
      anchored: anchored,
      hasSlash: hasSlash,
      pattern: RegExp('^${_globToRegExp(value)}\$'),
    );
  }

  bool matches(String path, {required bool isDirectory}) {
    if (directoryOnly && !isDirectory) return false;
    final relativePath = baseDirectory.isEmpty
        ? path
        : path.startsWith('$baseDirectory/')
        ? path.substring(baseDirectory.length + 1)
        : '';
    if (relativePath.isEmpty) return false;
    if (anchored || hasSlash) return pattern.hasMatch(relativePath);
    return relativePath.split('/').any(pattern.hasMatch);
  }

  static String _globToRegExp(String glob) {
    final result = StringBuffer();
    for (var index = 0; index < glob.length; index++) {
      final character = glob[index];
      if (character == r'\' && index + 1 < glob.length) {
        result.write(RegExp.escape(glob[++index]));
      } else if (character == '*') {
        final doubleStar = index + 1 < glob.length && glob[index + 1] == '*';
        if (doubleStar) {
          index++;
          final followedBySlash =
              index + 1 < glob.length && glob[index + 1] == '/';
          if (followedBySlash) {
            index++;
            result.write('(?:.*/)?');
          } else {
            result.write('.*');
          }
        } else {
          result.write('[^/]*');
        }
      } else if (character == '?') {
        result.write('[^/]');
      } else if (character == '[') {
        final end = glob.indexOf(']', index + 1);
        if (end < 0) {
          result.write(r'\[');
        } else {
          var contents = glob.substring(index + 1, end);
          if (contents.startsWith('!')) contents = '^${contents.substring(1)}';
          result.write('[$contents]');
          index = end;
        }
      } else {
        result.write(RegExp.escape(character));
      }
    }
    return result.toString();
  }
}

/// Reads and parses ignore rules from [path], scoped to [baseDirectory].
List<GitIgnoreRule> readIgnoreFile(String path, String baseDirectory) {
  final file = File(path);
  if (!file.existsSync()) return const [];
  final lines = file.readAsLinesSync();
  final rules = <GitIgnoreRule>[];
  for (final line in lines) {
    final rule = GitIgnoreRule.parse(line, baseDirectory);
    if (rule != null) rules.add(rule);
  }
  return rules;
}

/// Returns whether [path] (or any of its ancestor directories) is ignored by
/// [rules].
bool isPathIgnored(
  String path,
  List<GitIgnoreRule> rules, {
  required bool isDirectory,
}) {
  final components = path.split('/');
  var candidate = '';
  for (var index = 0; index < components.length; index++) {
    candidate = index == 0
        ? components[index]
        : '$candidate/${components[index]}';
    final candidateIsDirectory = index < components.length - 1 || isDirectory;
    var ignored = false;
    for (final rule in rules) {
      if (rule.matches(candidate, isDirectory: candidateIsDirectory)) {
        ignored = !rule.negated;
      }
    }
    if (ignored) return true;
  }
  return false;
}

/// Collects every ancestor directory path containing at least one entry in
/// [trackedPaths].
Set<String> trackedParentDirectories(Iterable<String> trackedPaths) {
  final directories = <String>{};
  for (final path in trackedPaths) {
    var slash = path.indexOf('/');
    while (slash >= 0) {
      directories.add(path.substring(0, slash));
      slash = path.indexOf('/', slash + 1);
    }
  }
  return directories;
}
