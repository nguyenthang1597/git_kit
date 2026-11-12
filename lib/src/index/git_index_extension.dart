import 'package:meta/meta.dart';

/// An index extension preserved byte-for-byte when the index is rewritten.
@immutable
class GitIndexExtension {
  new({required this.signature, required List<int> data})
    : data = List.unmodifiable(data) {
    if (!RegExp(r'^[A-Za-z]{4}$').hasMatch(signature)) {
      throw ArgumentError.value(signature, 'signature');
    }
    if (data.any((byte) => byte < 0 || byte > 0xff)) {
      throw ArgumentError.value(
        data,
        'data',
        'Bytes must be in the range 0-255.',
      );
    }
  }

  final List<int> data;
  final String signature;
}
