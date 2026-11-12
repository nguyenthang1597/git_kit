import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  test('serializes tree entries', () {
    final blobId = GitObjectId.parse(
      'ce013625030ba8dba906f756967f9e9ca394464a',
    );

    final tree = GitTree(
      entries: [
        GitTreeEntry(
          name: 'README.md',
          mode: GitFileMode.regularFile,
          objectId: blobId,
        ),
      ],
    );

    final bytes = tree.encode();

    expect(bytes.take(10).toList(), '100644 REA'.codeUnits);

    expect(bytes[16], 0);
    expect(bytes.length, 16 + 1 + 20);
  });

  test('sorts entries', () {
    final id = GitObjectId.parse('0000000000000000000000000000000000000001');

    final tree = GitTree(
      entries: [
        GitTreeEntry(
          name: 'z.txt',
          mode: GitFileMode.regularFile,
          objectId: id,
        ),
        GitTreeEntry(
          name: 'a.txt',
          mode: GitFileMode.regularFile,
          objectId: id,
        ),
      ],
    );

    final bytes = tree.encode();

    expect(String.fromCharCodes(bytes.take(12)), '100644 a.txt');
  });
}
