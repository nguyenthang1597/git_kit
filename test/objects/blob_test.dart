import 'dart:convert';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  group('GitBlob', () {
    test('serializes blob correctly', () {
      final blob = GitBlob.text('hello\n');

      expect(blob.type, GitObjectType.blob);

      expect(utf8.decode(blob.serialize()), 'blob 6\x00hello\n');
    });

    test('generates correct Git SHA-1', () {
      final blob = GitBlob.text('hello\n');

      expect(blob.id.hex, 'ce013625030ba8dba906f756967f9e9ca394464a');
    });

    test('preserves binary content', () {
      final content = [0, 1, 2, 255, 128];

      final blob = GitBlob(content);

      expect(blob.encode(), content);
    });
  });
}
