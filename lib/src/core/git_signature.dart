class GitSignature {
  new({
    required this.name,
    required this.email,
    required this.timestamp,
    required this.timezone,
  }) {
    if (name.isEmpty || name.contains('\n') || name.contains('\r')) {
      throw ArgumentError.value(name, 'name');
    }

    if (email.isEmpty ||
        email.contains('<') ||
        email.contains('>') ||
        email.contains('\n') ||
        email.contains('\r')) {
      throw ArgumentError.value(email, 'email');
    }

    if (!RegExp(r'^[+-](?:[01][0-9]|2[0-3])[0-5][0-9]$').hasMatch(timezone)) {
      throw ArgumentError.value(timezone, 'timezone');
    }
  }

  final String email;
  final String name;
  final DateTime timestamp;

  /// Git timezone format, for example +0700.
  final String timezone;

  String encode() {
    final unixTimestamp = timestamp.toUtc().millisecondsSinceEpoch ~/ 1000;

    return '$name <$email> $unixTimestamp $timezone';
  }
}
