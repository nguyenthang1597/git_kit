/// Parsed key used by the local repository configuration API.
class GitConfigKey {
  new _({required this.section, required this.subsection, required this.name});

  factory parse(String value) {
    final firstDot = value.indexOf('.');
    final lastDot = value.lastIndexOf('.');
    if (firstDot <= 0 ||
        lastDot == value.length - 1 ||
        (lastDot > firstDot && lastDot == firstDot + 1)) {
      throw FormatException('Invalid Git config key: $value');
    }

    final section = value.substring(0, firstDot);
    final subsection = firstDot == lastDot
        ? null
        : value.substring(firstDot + 1, lastDot);
    final name = value.substring(lastDot + 1);
    if (!_namePattern.hasMatch(section) || !_namePattern.hasMatch(name)) {
      throw FormatException('Invalid Git config key: $value');
    }
    if (subsection != null &&
        (subsection.isEmpty ||
            subsection.contains('\x00') ||
            subsection.contains('\n') ||
            subsection.contains('\r'))) {
      throw FormatException('Invalid Git config key: $value');
    }

    return GitConfigKey._(
      section: section.toLowerCase(),
      subsection: subsection,
      name: name.toLowerCase(),
    );
  }

  static final _namePattern = RegExp(r'^[A-Za-z][A-Za-z0-9-]*$');

  final String name;
  final String? subsection;
  final String section;

  String get canonicalName => [section, ?subsection, name].join('.');

  bool matches({
    required String section,
    required String? subsection,
    required String name,
  }) =>
      this.section == section.toLowerCase() &&
      this.subsection == subsection &&
      this.name == name.toLowerCase();
}

/// Small local-config reader/writer that preserves unrelated lines verbatim.
///
/// It supports standard sections, quoted subsections, simple assignments, and
/// Git's common quoted-value escapes. Includes and advanced config extensions
/// are retained as text but are not evaluated by the pure-Dart backend.
class DartGitConfigDocument {
  static final _sectionPattern = RegExp(
    r'^\s*\[([A-Za-z][A-Za-z0-9-]*)(?:\s+"((?:[^"\\]|\\.)*)")?\]\s*(?:[#;].*)?$',
  );
  static final _assignmentPattern = RegExp(
    r'^\s*([A-Za-z][A-Za-z0-9-]*)(?:\s*=\s*(.*)|\s+(.+))?$',
  );

  static String? getValue(String content, GitConfigKey key) {
    String? section;
    String? subsection;
    String? value;

    for (final line in content.split('\n')) {
      final parsedSection = _parseSection(line);
      if (parsedSection != null) {
        section = parsedSection.$1;
        subsection = parsedSection.$2;
        continue;
      }
      if (line.trimLeft().startsWith('[')) {
        section = null;
        subsection = null;
        continue;
      }

      if (section == null) continue;
      final assignment = _parseAssignment(line);
      if (assignment == null ||
          !key.matches(
            section: section,
            subsection: subsection,
            name: assignment.$1,
          )) {
        continue;
      }
      value = _parseValue(assignment.$2);
    }

    return value;
  }

  static String setValue(String content, GitConfigKey key, String value) {
    if (value.contains('\x00')) {
      throw ArgumentError.value(value, 'value', 'Cannot contain NUL');
    }

    final lines = content.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();

    var section = '';
    String? subsection;
    var replaced = false;
    final output = <String>[];

    for (final line in lines) {
      final parsedSection = _parseSection(line);
      if (parsedSection != null) {
        section = parsedSection.$1;
        subsection = parsedSection.$2;
        output.add(line);
        continue;
      }
      if (line.trimLeft().startsWith('[')) {
        section = '';
        subsection = null;
        output.add(line);
        continue;
      }

      final assignment = section.isEmpty ? null : _parseAssignment(line);
      if (assignment != null &&
          key.matches(
            section: section,
            subsection: subsection,
            name: assignment.$1,
          )) {
        if (!replaced) {
          output.add('\t${key.name} = ${_quote(value)}');
          replaced = true;
        }
        continue;
      }
      output.add(line);
    }

    if (!replaced) {
      if (output.isNotEmpty && output.last.trim().isNotEmpty) {
        output.add('');
      }
      output
        ..add(_sectionHeader(key))
        ..add('\t${key.name} = ${_quote(value)}');
    }

    return '${output.join('\n')}\n';
  }

  static (String, String?)? _parseSection(String line) {
    final match = _sectionPattern.firstMatch(line);
    if (match == null) return null;
    final subsection = match.group(2);
    return (
      match.group(1)!.toLowerCase(),
      subsection == null ? null : _unquote(subsection),
    );
  }

  static (String, String)? _parseAssignment(String line) {
    final trimmed = line.trimLeft();
    if (trimmed.isEmpty || trimmed.startsWith('#') || trimmed.startsWith(';')) {
      return null;
    }

    final match = _assignmentPattern.firstMatch(line);
    if (match == null) return null;
    final name = match.group(1)!;
    final rawValue = match.group(2) ?? match.group(3) ?? '';
    return (name, rawValue);
  }

  static String _parseValue(String value) {
    final trimmed = value.trimLeft();
    if (trimmed.startsWith('"')) {
      var escaped = false;
      final decoded = StringBuffer();
      var closingQuote = -1;
      for (var index = 1; index < trimmed.length; index++) {
        final character = trimmed[index];
        if (escaped) {
          decoded.write(_decodeEscape(character));
          escaped = false;
        } else if (character == r'\') {
          escaped = true;
        } else if (character == '"') {
          closingQuote = index;
          break;
        } else {
          decoded.write(character);
        }
      }
      if (closingQuote < 0 || escaped) {
        throw const FormatException('Unterminated quoted Git config value');
      }
      final tail = trimmed.substring(closingQuote + 1).trimLeft();
      if (tail.isNotEmpty && !tail.startsWith('#') && !tail.startsWith(';')) {
        throw const FormatException('Unexpected text after Git config value');
      }
      return decoded.toString();
    }

    final decoded = StringBuffer();
    for (var index = 0; index < trimmed.length; index++) {
      final character = trimmed[index];
      if (character == r'\' && index + 1 < trimmed.length) {
        final next = trimmed[index + 1];
        if (next == '"' || next == r'\') {
          decoded.write(next);
          index++;
          continue;
        }
      }
      if ((character == '#' || character == ';') &&
          index > 0 &&
          _isWhitespace(trimmed[index - 1])) {
        break;
      }
      decoded.write(character);
    }
    return decoded.toString().trimRight();
  }

  static String _sectionHeader(GitConfigKey key) {
    final subsection = key.subsection;
    if (subsection == null) return '[${key.section}]';
    return '[${key.section} "${_escape(subsection)}"]';
  }

  static String _quote(String value) => '"${_escape(value)}"';

  static String _escape(String value) => value
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n')
      .replaceAll('\t', r'\t')
      .replaceAll('\b', r'\b')
      .replaceAll('\r', r'\r');

  static String _unquote(String value) => _parseValue('"$value"');

  static String _decodeEscape(String character) => switch (character) {
    'n' => '\n',
    't' => '\t',
    'b' => '\b',
    'r' => '\r',
    r'\' => r'\',
    '"' => '"',
    _ => throw const FormatException('Invalid escape in Git config value'),
  };

  static bool _isWhitespace(String character) =>
      character == ' ' || character == '\t';
}
