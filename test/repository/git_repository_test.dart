import 'dart:io';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  final nativeGitSkip = _nativeGitSkipReason();
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'dart_git_test_',
    );
  });

  tearDown(() async {
    if (temporaryDirectory.existsSync()) {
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
  });

  test(
    'parses stored blobs, trees, commits, and tags into typed objects',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      final blob = GitBlob.text('typed object\n');
      final blobId = await repository.writeObject(blob);
      final tree = GitTree(
        entries: [
          GitTreeEntry(
            name: 'file.txt',
            mode: GitFileMode.regularFile,
            objectId: blobId,
          ),
        ],
      );
      final treeId = await repository.writeObject(tree);
      final signature = GitSignature(
        name: 'Dart Git',
        email: 'dart@example.test',
        timestamp: DateTime.utc(2024),
        timezone: '+0000',
      );
      final commit = GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'initial commit\n',
      );
      final commitId = await repository.writeObject(commit);
      final tag = GitTag(
        objectId: commitId,
        objectType: GitObjectType.commit,
        name: 'v1.0.0',
        tagger: signature,
        message: 'first release\n',
      );
      final tagId = await repository.writeObject(tag);

      final parsedBlob = await repository.readTypedObject(blobId);
      final parsedTree = await repository.readTypedObject(treeId);
      final parsedCommit = await repository.readTypedObject(commitId);
      final parsedTag = await repository.readTypedObject(tagId);

      expect(parsedBlob, isA<GitBlob>());
      expect(parsedTree, isA<GitTree>());
      expect(parsedCommit, isA<GitCommit>());
      expect(parsedTag, isA<GitTag>());
      expect(parsedBlob?.encode(), blob.encode());
      expect(parsedTree?.encode(), tree.encode());
      expect(parsedCommit?.encode(), commit.encode());
      expect(parsedTag?.encode(), tag.encode());
      expect(parsedCommit?.id, commitId);
      expect(parsedTag?.id, tagId);
    },
  );

  test('reads and updates local config in the pure-Dart backend', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    expect(await repository.getConfig('core.repositoryformatversion'), '0');

    await repository.setConfig('user.name', 'Dart "User"');
    await repository.setConfig(
      'remote.origin.url',
      'https://example.test/repo',
    );
    expect(await repository.getConfig('user.name'), 'Dart "User"');
    expect(
      await repository.getConfig('remote.origin.url'),
      'https://example.test/repo',
    );

    await GitRepository.init(temporaryDirectory);
    expect(await repository.getConfig('user.name'), 'Dart "User"');
    expect(await repository.getConfig('core.repositoryformatversion'), '0');
  });

  test('reads and updates local config in the native backend', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    await repository.setConfig('user.name', 'Native User');

    expect(await repository.getConfig('user.name'), 'Native User');
    expect(await repository.getConfig('missing.key'), isNull);
  }, skip: nativeGitSkip);

  test('throws typed errors for repository and object failures', () async {
    await expectLater(
      GitRepository.open(Directory('${temporaryDirectory.path}/missing')),
      throwsA(isA<GitRepositoryNotFoundException>()),
    );

    final repository = await GitRepository.init(temporaryDirectory);
    final missingId = GitObjectId.parse(
      '0000000000000000000000000000000000000001',
    );
    expect(await repository.readObject(missingId), isNull);
    await expectLater(
      repository.requireObject(missingId),
      throwsA(isA<GitObjectNotFoundException>()),
    );
    await expectLater(
      repository.readObject(
        GitObjectId.parse(
          List<String>.filled(64, 'a').join(),
          algorithm: GitHashAlgorithm.sha256,
        ),
      ),
      throwsA(isA<UnsupportedGitFormatException>()),
    );
  });

  test('round-trips empty and binary blobs through loose storage', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final blobs = [
      GitBlob([]),
      GitBlob([0, 255, 128, 1, 0]),
    ];

    for (final blob in blobs) {
      final id = await repository.writeObject(blob);
      final stored = await repository.requireObject(id);
      expect(stored.content, blob.content);
      expect((await repository.requireTypedObject(id)).encode(), blob.encode());
    }
  });

  test('repeated and concurrent writes are safe', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final blob = GitBlob.text('same content');
    final firstId = await repository.writeObject(blob);
    final secondId = await repository.writeObject(blob);
    expect(secondId, firstId);

    final concurrentIds = await Future.wait(
      List<Future<GitObjectId>>.generate(
        32,
        (_) => repository.writeObject(blob),
      ),
    );
    expect(concurrentIds, everyElement(firstId));
    expect((await repository.requireObject(firstId)).content, blob.content);
  });

  test(
    'reports malformed and corrupt loose objects with typed errors',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      final malformedObjects = <(GitObjectId, List<int>)>[
        (
          GitObjectId.parse('0000000000000000000000000000000000000002'),
          [0, 1, 2],
        ),
        (
          GitObjectId.parse('0000000000000000000000000000000000000003'),
          ZLibEncoder().convert('no header'.codeUnits),
        ),
        (
          GitObjectId.parse('0000000000000000000000000000000000000004'),
          ZLibEncoder().convert([
            ...'unknown 1'.codeUnits,
            0,
            ...'x'.codeUnits,
          ]),
        ),
        (
          GitObjectId.parse('0000000000000000000000000000000000000005'),
          ZLibEncoder().convert([...'blob x'.codeUnits, 0, 120]),
        ),
        (
          GitObjectId.parse('0000000000000000000000000000000000000006'),
          ZLibEncoder().convert([...'blob 2'.codeUnits, 0, 120]),
        ),
        (
          GitObjectId.parse('0000000000000000000000000000000000000007'),
          ZLibEncoder().convert([...'blob 1'.codeUnits, 0, 120]),
        ),
      ];

      for (final (id, compressedObject) in malformedObjects) {
        await _writeLooseObjectFile(temporaryDirectory, id, compressedObject);
        await expectLater(
          repository.readObject(id),
          throwsA(isA<GitObjectFormatException>()),
          reason: 'Malformed object $id should be rejected',
        );
      }
    },
  );

  test('wraps native process launch failures in a typed error', () async {
    final backend = NativeGitBackend(
      directory: Directory('${temporaryDirectory.path}/missing'),
    );
    final id = GitObjectId.parse('0000000000000000000000000000000000000001');

    await expectLater(
      backend.readObject(id),
      throwsA(isA<GitProcessException>()),
    );
  });

  test('opens a repository when called from a nested directory', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final blob = GitBlob.text('nested lookup');
    final id = await repository.writeObject(blob);
    final nestedDirectory = Directory('${temporaryDirectory.path}/src/lib');
    await nestedDirectory.create(recursive: true);

    final opened = await GitRepository.open(nestedDirectory);
    expect((await opened.readObject(id))?.content, blob.content);
  });

  test('opens a linked worktree gitdir file', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final blob = GitBlob.text('linked worktree');
    final id = await repository.writeObject(blob);
    final linkedWorktree = Directory('${temporaryDirectory.path}/linked');
    await linkedWorktree.create();
    final worktreeGitDirectory = Directory(
      '${temporaryDirectory.path}/.git/worktrees/linked',
    );
    await worktreeGitDirectory.create(recursive: true);
    await File('${worktreeGitDirectory.path}/HEAD')
        .writeAsString('ref: refs/heads/main\n');
    await File('${worktreeGitDirectory.path}/commondir')
        .writeAsString('../..\n');
    await File('${linkedWorktree.path}/.git')
        .writeAsString('gitdir: ${worktreeGitDirectory.path}\n');

    final opened = await GitRepository.open(linkedWorktree);
    expect((await opened.readObject(id))?.content, blob.content);
  });

  test('opens a bare repository', () async {
    final bareDirectory = Directory('${temporaryDirectory.path}/bare');
    await Directory('${bareDirectory.path}/objects').create(recursive: true);
    await Directory('${bareDirectory.path}/refs/heads').create(recursive: true);
    await File('${bareDirectory.path}/HEAD')
        .writeAsString('ref: refs/heads/main\n');

    final repository = await GitRepository.open(bareDirectory);
    final blob = GitBlob.text('bare repository');
    final id = await repository.writeObject(blob);
    expect((await repository.readObject(id))?.content, blob.content);
  });

  test(
    'native backend interoperates with the pure-Dart object format',
    () async {
      final repository = await GitRepository.init(
        temporaryDirectory,
        backend: GitBackendType.native,
      );
      final blob = GitBlob([0, 1, 2, 255, 128]);
      final id = await repository.writeObject(blob);
      final stored = await repository.readObject(id);

      expect(id, blob.id);
      expect(stored?.content, blob.content);

      final dartRepository = await GitRepository.open(temporaryDirectory);
      expect((await dartRepository.readObject(id))?.content, blob.content);
      final dartBlob = GitBlob.text('written by Dart');
      await dartRepository.writeObject(dartBlob);
      expect(
        (await repository.readObject(dartBlob.id))?.content,
        dartBlob.content,
      );
    },
    skip: nativeGitSkip,
  );
}

String? _nativeGitSkipReason() {
  try {
    final result = Process.runSync('git', ['--version']);
    if (result.exitCode == 0) return null;
    return 'Native Git tests skipped: `git --version` exited '
        '${result.exitCode}.';
  } on ProcessException catch (error) {
    return 'Native Git tests skipped: ${error.message}';
  }
}

Future<void> _writeLooseObjectFile(
  Directory repositoryDirectory,
  GitObjectId id,
  List<int> contents,
) async {
  final objectFile = File(
    '${repositoryDirectory.path}/.git/objects/${id.hex.substring(0, 2)}/'
    '${id.hex.substring(2)}',
  );
  await objectFile.parent.create(recursive: true);
  await objectFile.writeAsBytes(contents);
}
