enum GitFileMode {
  regularFile('100644'),
  executableFile('100755'),
  symbolicLink('120000'),
  directory('40000'),
  gitlink('160000');

  new(this.value);

  final String value;

  static GitFileMode fromValue(String value) {
    return GitFileMode.values.firstWhere(
      (mode) => mode.value == value,
      orElse: () => throw FormatException('Unsupported Git file mode: $value'),
    );
  }
}
