import 'dart:io';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'dart_git_test_',
    );
  });

  tearDown(() async {
    if (await temporaryDirectory.exists()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  test('pure-Dart backend initializes and round-trips an object', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final blob = GitBlob.text('hello from Dart\n');

    final id = await repository.writeObject(blob);
    final stored = await repository.readObject(id);

    expect(id, blob.id);
    expect(stored?.type, GitObjectType.blob);
    expect(stored?.content, blob.content);
    expect(await GitRepository.open(temporaryDirectory), isNotNull);
    final nativeRepository = await GitRepository.open(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    expect((await nativeRepository.readObject(id))?.content, blob.content);
  });

  test(
    'native backend interoperates with the pure-Dart object format',
    () async {
      try {
        final git = await Process.run('git', ['--version']);
        if (git.exitCode != 0) return;
      } on ProcessException {
        return;
      }

      final repository = await GitRepository.init(
        temporaryDirectory,
        backend: GitBackendType.native,
      );
      final blob = GitBlob([0, 1, 2, 255, 128]);
      final id = await repository.writeObject(blob);
      final stored = await repository.readObject(id);

      expect(id, blob.id);
      expect(stored?.content, blob.content);
    },
  );
}
