import 'dart:typed_data';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  test('round-trips v2, v3, and v4 index entries and optional extensions', () {
    final entries = [
      _entry('src/a.dart', ctimeSeconds: 123, size: 456),
      _entry('src/long-prefix-${List.filled(140, 'x').join()}.dart'),
      _entry('src/conflict.txt', stage: 1),
      _entry('src/conflict.txt', stage: 2, assumeValid: true),
    ];
    final extension = GitIndexExtension(
      signature: 'ZZZZ',
      data: const [0, 1, 2, 255],
    );

    for (final version in [2, 3, 4]) {
      final original = GitIndex(
        version: version,
        entries: entries,
        extensions: [extension],
      );
      final decoded = GitIndex.decode(original.encode());

      expect(decoded.version, version);
      expect(decoded.entries.map((entry) => entry.path), [
        'src/a.dart',
        'src/conflict.txt',
        'src/conflict.txt',
        'src/long-prefix-${List.filled(140, 'x').join()}.dart',
      ]);
      expect(decoded.entries[0].ctimeSeconds, 123);
      expect(decoded.entries[0].size, 456);
      expect(decoded.entries[1].stage, 1);
      expect(decoded.entries[2].stage, 2);
      expect(decoded.entries[2].assumeValid, isTrue);
      expect(decoded.extensions.single.signature, 'ZZZZ');
      expect(decoded.extensions.single.data, [0, 1, 2, 255]);
      expect(decoded.encode(), original.encode());
    }
  });

  test('preserves extended flags in version 3 and 4 entries', () {
    for (final version in [3, 4]) {
      final original = GitIndex(
        version: version,
        entries: [
          _entry('skip.txt', hasExtendedFlags: true, extendedFlags: 0x4000),
        ],
      );
      final decoded = GitIndex.decode(original.encode());
      expect(decoded.entries.single.hasExtendedFlags, isTrue);
      expect(decoded.entries.single.extendedFlags, 0x4000);
    }
  });

  test('rejects invalid checksums, versions, and required extensions', () {
    final bytes = GitIndex().encode();
    final corrupted = Uint8List.fromList(bytes)..[12] = 0;
    awaitExpectGitIndexFormat(corrupted);

    final unsupportedVersion = Uint8List.fromList(bytes)..[7] = 5;
    expect(
      () => GitIndex.decode(_rechecksum(unsupportedVersion)),
      throwsA(isA<UnsupportedGitFormatException>()),
    );

    final requiredExtension = GitIndexExtension(
      signature: 'ABCD',
      data: const [],
    );
    final withExtension = GitIndex(extensions: [requiredExtension]).encode();
    final extensionStart = withExtension.length - 20 - 8;
    final changedSignature = Uint8List.fromList(withExtension)
      ..[extensionStart] = 0x6c
      ..[extensionStart + 1] = 0x69
      ..[extensionStart + 2] = 0x6e
      ..[extensionStart + 3] = 0x6b;
    expect(
      () => GitIndex.decode(_rechecksum(changedSignature)),
      throwsA(isA<UnsupportedGitFormatException>()),
    );
  });

  test('validates paths, stages, modes, and extended flags by version', () {
    expect(
      () => GitIndex(entries: [_entry('../outside')]),
      throwsArgumentError,
    );
    expect(
      () => GitIndex(entries: [_entry('same.txt'), _entry('same.txt')]),
      throwsArgumentError,
    );
    expect(
      () => GitIndex(entries: [_entry('extended', hasExtendedFlags: true)]),
      throwsA(isA<GitIndexFormatException>()),
    );
  });
}

GitIndexEntry _entry(
  String path, {
  int stage = 0,
  bool assumeValid = false,
  int ctimeSeconds = 0,
  int size = 0,
  bool hasExtendedFlags = false,
  int extendedFlags = 0,
}) => GitIndexEntry(
  path: path,
  mode: GitFileMode.regularFile,
  objectId: GitObjectId.parse('0123456789abcdef0123456789abcdef01234567'),
  stage: stage,
  assumeValid: assumeValid,
  ctimeSeconds: ctimeSeconds,
  size: size,
  hasExtendedFlags: hasExtendedFlags,
  extendedFlags: extendedFlags,
);

List<int> _rechecksum(List<int> contents) {
  final bytes = contents.sublist(0, contents.length - 20);
  return [...bytes, ...GitObjectId.hash(bytes).toBytes()];
}

void awaitExpectGitIndexFormat(List<int> contents) {
  expect(
    () => GitIndex.decode(contents),
    throwsA(isA<GitIndexFormatException>()),
  );
}
