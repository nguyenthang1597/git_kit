import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  final nativeGitSkip = _nativeGitSkipReason();
  final sha256GitSkip = _sha256GitSkipReason();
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

  test('pure-Dart backend supports SHA-256 repositories end to end', () async {
    const algorithm = GitHashAlgorithm.sha256;
    final repository = await GitRepository.init(
      temporaryDirectory,
      hashAlgorithm: algorithm,
    );
    expect(await repository.hashAlgorithm, algorithm);

    final blob = GitBlob.text('SHA-256 repository content\n');
    final blobId = await repository.writeObject(blob);
    expect(blobId.algorithm, algorithm);
    expect(blobId, blob.idFor(algorithm));
    expect((await repository.requireBlob(blobId)).content, blob.content);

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
      name: 'SHA-256 Test',
      email: 'sha256@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    final commitId = await repository.createCommit(
      GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'SHA-256 commit\n',
      ),
      updateRef: 'refs/heads/main',
    );
    expect(commitId.algorithm, algorithm);
    expect(await repository.resolveRef('HEAD'), commitId);

    final tagId = await repository.createTag(
      'v1',
      commitId,
      tagger: signature,
      message: 'SHA-256 release\n',
    );
    final parsedBlob = await repository.requireTypedObject(blobId) as GitBlob;
    final parsedTree = await repository.requireTypedObject(treeId) as GitTree;
    final parsedCommit =
        await repository.requireTypedObject(commitId) as GitCommit;
    final parsedTag = await repository.requireTypedObject(tagId) as GitTag;
    expect(parsedBlob.content, blob.content);
    expect(parsedTree.entries.single.objectId, blobId);
    expect(parsedCommit.treeId, treeId);
    expect(parsedCommit.treeId.algorithm, algorithm);
    expect(parsedTag.objectId, commitId);
    expect(parsedTag.objectId.algorithm, algorithm);
    expect(await repository.readRef('refs/heads/main'), commitId);
    expect((await repository.listTags()).single.id, tagId);

    final index = GitIndex(
      hashAlgorithm: algorithm,
      entries: [
        GitIndexEntry(
          path: 'file.txt',
          mode: GitFileMode.regularFile,
          objectId: blobId,
          size: blob.content.length,
        ),
      ],
    );
    await repository.writeIndex(index);

    final reopened = await GitRepository.open(temporaryDirectory);
    expect(await reopened.hashAlgorithm, algorithm);
    final indexRoundTrip = await reopened.readIndex();
    expect(indexRoundTrip.hashAlgorithm, algorithm);
    expect(indexRoundTrip.entries.single.objectId, blobId);
    expect(indexRoundTrip.encode(), index.encode());
    expect((await reopened.requireCommit(commitId)).treeId, treeId);
    expect(await reopened.resolveRef('refs/tags/v1'), tagId);
  });

  test(
    'native Git SHA-256 packs interoperate with the pure-Dart backend',
    () async {
      const algorithm = GitHashAlgorithm.sha256;
      final nativeRepository = await GitRepository.init(
        temporaryDirectory,
        backend: GitBackendType.native,
        hashAlgorithm: algorithm,
      );
      expect(await nativeRepository.hashAlgorithm, algorithm);

      final blob = GitBlob.text('packed SHA-256 object\n');
      final blobId = await nativeRepository.writeObject(blob);
      expect(blobId, blob.idFor(algorithm));
      final treeId = await nativeRepository.writeObject(
        GitTree(
          entries: [
            GitTreeEntry(
              name: 'packed.txt',
              mode: GitFileMode.regularFile,
              objectId: blobId,
            ),
          ],
        ),
      );
      final signature = GitSignature(
        name: 'SHA-256 Native Test',
        email: 'sha256-native@example.test',
        timestamp: DateTime.utc(2024),
        timezone: '+0000',
      );
      final commitId = await nativeRepository.createCommit(
        GitCommit(
          treeId: treeId,
          author: signature,
          committer: signature,
          message: 'packed SHA-256 commit\n',
        ),
        updateRef: 'refs/heads/main',
      );
      var latestTreeId = treeId;
      var latestCommitId = commitId;
      final deltaBlobIds = <GitObjectId>[];
      final deltaContents = <String>[];
      final base = List<int>.generate(
        60000,
        (index) => (index * 31 + index ~/ 11) % 26 + 97,
      );
      for (var version = 0; version < 6; version++) {
        final content = String.fromCharCodes(base).replaceRange(
          version * 97,
          version * 97 + 1,
          String.fromCharCode(65 + version),
        );
        deltaContents.add(content);
        final deltaBlobId = await nativeRepository.writeObject(
          GitBlob.text(content),
        );
        deltaBlobIds.add(deltaBlobId);
        latestTreeId = await nativeRepository.writeObject(
          GitTree(
            entries: [
              GitTreeEntry(
                name: 'delta.txt',
                mode: GitFileMode.regularFile,
                objectId: deltaBlobId,
              ),
            ],
          ),
        );
        latestCommitId = await nativeRepository.createCommit(
          GitCommit(
            treeId: latestTreeId,
            parentIds: [latestCommitId],
            author: signature,
            committer: signature,
            message: 'SHA-256 delta version $version\n',
          ),
          updateRef: 'refs/heads/main',
          expectedOld: latestCommitId,
        );
      }
      final tagId = await nativeRepository.createTag(
        'packed-v1',
        latestCommitId,
        tagger: signature,
        message: 'packed SHA-256 tag\n',
      );
      await nativeRepository.writeIndex(
        GitIndex(
          hashAlgorithm: algorithm,
          entries: [
            GitIndexEntry(
              path: 'packed.txt',
              mode: GitFileMode.regularFile,
              objectId: blobId,
              size: blob.content.length,
            ),
          ],
        ),
      );
      final nativeIndex = await Process.run('git', [
        '-C',
        temporaryDirectory.path,
        'ls-files',
        '--stage',
      ]);
      expect(nativeIndex.exitCode, 0, reason: '${nativeIndex.stderr}');
      expect(nativeIndex.stdout, contains('${blobId.hex} 0\tpacked.txt'));
      await nativeRepository.repack();
      final packIndex =
          Directory('${temporaryDirectory.path}/.git/objects/pack')
              .listSync()
              .whereType<File>()
              .singleWhere((file) => file.path.endsWith('.idx'));
      final verification = await Process.run('git', [
        '-C',
        temporaryDirectory.path,
        'verify-pack',
        '-v',
        packIndex.path,
      ]);
      expect(verification.exitCode, 0, reason: '${verification.stderr}');
      final hasDelta = (verification.stdout as String).split('\n').any((line) {
        final fields = line.split(' ');
        return fields.length >= 7 &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(fields[0]);
      });
      expect(
        hasDelta,
        isTrue,
        reason: 'Git did not create a SHA-256 pack delta in the fixture.',
      );

      final dartRepository = await GitRepository.open(temporaryDirectory);
      expect(await dartRepository.hashAlgorithm, algorithm);
      expect((await dartRepository.requireBlob(blobId)).content, blob.content);
      expect(
        (await dartRepository.requireTree(treeId)).entries.single.objectId,
        blobId,
      );
      expect((await dartRepository.requireCommit(commitId)).treeId, treeId);
      expect(
        (await dartRepository.requireTree(latestTreeId))
            .entries
            .single
            .objectId,
        deltaBlobIds.last,
      );
      expect(
        (await dartRepository.requireCommit(latestCommitId)).treeId,
        latestTreeId,
      );
      for (var index = 0; index < deltaBlobIds.length; index++) {
        expect(
          (await dartRepository.requireBlob(deltaBlobIds[index])).text,
          deltaContents[index],
        );
      }
      final parsedTag =
          await dartRepository.requireTypedObject(tagId) as GitTag;
      expect(parsedTag.objectId, latestCommitId);
      expect(
        (await dartRepository.readIndex()).entries.single.objectId,
        blobId,
      );
      expect(await dartRepository.resolveRef('refs/tags/packed-v1'), tagId);

      final dartWrittenBlob = GitBlob.text('written by pure Dart\n');
      final dartWrittenBlobId = await dartRepository.writeObject(
        dartWrittenBlob,
      );
      expect(dartWrittenBlobId, dartWrittenBlob.idFor(algorithm));
      final nativeRead = await Process.run('git', [
        '-C',
        temporaryDirectory.path,
        'cat-file',
        'blob',
        dartWrittenBlobId.hex,
      ]);
      expect(nativeRead.exitCode, 0, reason: '${nativeRead.stderr}');
      expect(nativeRead.stdout, dartWrittenBlob.text);
    },
    skip: sha256GitSkip,
  );

  test('pure-Dart backend streams loose blob reads and writes', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final content = List<int>.generate(256 * 1024, (index) => index & 0xff);

    Stream<List<int>> chunks() async* {
      for (var offset = 0; offset < content.length; offset += 8192) {
        final end = offset + 8192 < content.length
            ? offset + 8192
            : content.length;
        yield Uint8List.fromList(content.sublist(offset, end));
      }
    }

    final id = await repository.writeBlobStream(chunks(), size: content.length);
    final expectedId = GitObjectId.hash([
      ...ascii.encode('blob ${content.length}'),
      0,
      ...content,
    ]);
    expect(id, expectedId);

    final streamedContent = <int>[];
    await repository.readBlobStream(id).forEach(streamedContent.addAll);
    expect(streamedContent, content);

    await expectLater(
      repository.writeBlobStream(Stream.value([1, 2]), size: 3),
      throwsArgumentError,
    );
  });

  test('native backend streams blob reads and writes through Git', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    final content = List<int>.generate(64 * 1024, (index) => index & 0xff);
    final id = await repository.writeBlobStream(
      Stream<List<int>>.fromIterable([
        content.sublist(0, 16384),
        content.sublist(16384, 32768),
        content.sublist(32768, 49152),
        content.sublist(49152),
      ]),
      size: content.length,
    );
    final streamedContent = <int>[];
    await repository.readBlobStream(id).forEach(streamedContent.addAll);
    expect(streamedContent, content);
    await expectLater(
      repository.writeBlobStream(Stream.value([1]), size: 2),
      throwsArgumentError,
    );
  }, skip: nativeGitSkip);

  test('pure-Dart backend reads relative alternate object databases', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final alternateRepository = await GitRepository.init(
      Directory('${temporaryDirectory.path}/alternate'),
    );
    final blob = GitBlob.text('from alternate storage\n');
    final blobId = await alternateRepository.writeObject(blob);

    final primaryObjects = Directory('${temporaryDirectory.path}/.git/objects');
    final primaryAlternates = File('${primaryObjects.path}/info/alternates');
    await primaryAlternates.parent.create(recursive: true);
    await primaryAlternates.writeAsString('../../alternate/.git/objects\n');
    final alternateObjects = Directory(
      '${temporaryDirectory.path}/alternate/.git/objects',
    );
    final alternateAlternates = File(
      '${alternateObjects.path}/info/alternates',
    );
    await alternateAlternates.parent.create(recursive: true);
    await alternateAlternates.writeAsString('../../../.git/objects\n');

    expect((await repository.requireBlob(blobId)).text, blob.text);
    final streamedAlternate = <int>[];
    await repository.readBlobStream(blobId).forEach(streamedAlternate.addAll);
    expect(streamedAlternate, blob.content);
    final missingId = GitBlob.text('not present in either object store').id;
    expect(await repository.readObject(missingId), isNull);

    final primaryBlob = GitBlob.text('written to primary storage\n');
    final primaryBlobId = await repository.writeObject(primaryBlob);
    expect(
      File(
        '${primaryObjects.path}/${primaryBlobId.hex.substring(0, 2)}/'
        '${primaryBlobId.hex.substring(2)}',
      ).existsSync(),
      isTrue,
    );
  });

  test(
    'pure-Dart backend honors a primary object-directory override',
    () async {
      final objectDirectory = Directory(
        '${temporaryDirectory.path}/custom-objects',
      );
      final backend = DartGitBackend(
        directory: temporaryDirectory,
        objectDirectory: objectDirectory,
      );
      await backend.initialize();
      final blob = GitBlob.text('custom object directory\n');
      final id = await backend.writeObject(blob);

      expect(await backend.isRepository, isTrue);
      expect(
        File(
          '${objectDirectory.path}/${id.hex.substring(0, 2)}/'
          '${id.hex.substring(2)}',
        ).existsSync(),
        isTrue,
      );
      expect((await backend.readObject(id))?.content, blob.content);
    },
  );

  test('pure-Dart backend reads packed objects and resolves deltas', () async {
    final initialized = await Process.run('git', [
      'init',
      '--quiet',
      temporaryDirectory.path,
    ]);
    expect(initialized.exitCode, 0, reason: '${initialized.stderr}');

    Future<String> runGit(List<String> arguments) async {
      final result = await Process.run('git', [
        '-C',
        temporaryDirectory.path,
        ...arguments,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return (result.stdout as String).trim();
    }

    await runGit(['config', 'user.name', 'Pack Test']);
    await runGit(['config', 'user.email', 'pack@example.test']);
    final file = File('${temporaryDirectory.path}/delta.txt');
    final base = List<int>.generate(
      60000,
      (index) => (index * 31 + index ~/ 11) % 26 + 97,
    );
    final contents = <String>[];
    final blobIds = <GitObjectId>[];
    final commitIds = <GitObjectId>[];
    for (var version = 0; version < 6; version++) {
      final content = String.fromCharCodes(base).replaceRange(
        version * 97,
        version * 97 + 1,
        String.fromCharCode(65 + version),
      );
      contents.add(content);
      await file.writeAsString(content);
      await runGit(['add', 'delta.txt']);
      await runGit(['commit', '--quiet', '-m', 'version $version']);
      blobIds.add(
        GitObjectId.parse(await runGit(['rev-parse', 'HEAD:delta.txt'])),
      );
      commitIds.add(GitObjectId.parse(await runGit(['rev-parse', 'HEAD'])));
    }
    await runGit(['repack', '-adf', '--window=50', '--depth=50']);

    final indexFile = Directory('${temporaryDirectory.path}/.git/objects/pack')
        .listSync()
        .whereType<File>()
        .singleWhere((entry) => entry.path.endsWith('.idx'));
    final verification = await runGit(['verify-pack', '-v', indexFile.path]);
    final hasDelta = verification.split('\n').any((line) {
      final fields = line.split(' ');
      return fields.length >= 7 &&
          RegExp(r'^[0-9a-f]{40}$').hasMatch(fields[0]);
    });
    expect(
      hasDelta,
      isTrue,
      reason: 'Git did not create a delta in the fixture.',
    );

    final repository = await GitRepository.open(temporaryDirectory);
    for (var index = 0; index < contents.length; index++) {
      final storedBlob = await repository.readObject(blobIds[index]);
      expect(storedBlob?.type, GitObjectType.blob);
      expect(storedBlob?.content, utf8.encode(contents[index]));
      final streamedBlob = <int>[];
      await repository
          .readBlobStream(blobIds[index])
          .forEach(streamedBlob.addAll);
      expect(streamedBlob, utf8.encode(contents[index]));
      final storedCommit = await repository.readObject(commitIds[index]);
      expect(storedCommit?.type, GitObjectType.commit);
    }
  }, skip: nativeGitSkip);

  test('pure-Dart backend rejects native-only object maintenance', () async {
    final repository = await GitRepository.init(temporaryDirectory);

    await expectLater(
      repository.repack(),
      throwsA(
        isA<GitOperationNotSupportedException>().having(
          (error) => error.operation,
          'operation',
          'repack',
        ),
      ),
    );
    await expectLater(
      repository.garbageCollect(),
      throwsA(
        isA<GitOperationNotSupportedException>().having(
          (error) => error.operation,
          'operation',
          'garbage collection',
        ),
      ),
    );
  });

  test(
    'native backend delegates repacking and garbage collection to Git',
    () async {
      final repository = await GitRepository.init(
        temporaryDirectory,
        backend: GitBackendType.native,
      );
      final blob = GitBlob.text('retained packed object\n');
      final blobId = await repository.writeObject(blob);
      final treeId = await repository.writeObject(
        GitTree(
          entries: [
            GitTreeEntry(
              name: 'file.txt',
              mode: GitFileMode.regularFile,
              objectId: blobId,
            ),
          ],
        ),
      );
      final signature = GitSignature(
        name: 'Pack Test',
        email: 'pack@example.test',
        timestamp: DateTime.utc(2024),
        timezone: '+0000',
      );
      await repository.createCommit(
        GitCommit(
          treeId: treeId,
          author: signature,
          committer: signature,
          message: 'packed commit\n',
        ),
        updateRef: 'refs/heads/main',
      );

      await repository.repack();
      final packDirectory = Directory(
        '${temporaryDirectory.path}/.git/objects/pack',
      );
      expect(
        packDirectory.listSync().whereType<File>().any(
          (file) => file.path.endsWith('.pack'),
        ),
        isTrue,
      );
      expect((await repository.requireBlob(blobId)).text, blob.text);

      await repository.garbageCollect();
      expect((await repository.requireBlob(blobId)).text, blob.text);
    },
    skip: nativeGitSkip,
  );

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

  test('reads and atomically writes the pure-Dart repository index', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    expect((await repository.readIndex()).entries, isEmpty);

    final blobId = await repository.writeObject(GitBlob.text('indexed file'));
    final index = GitIndex(
      entries: [
        GitIndexEntry(
          path: 'src/file.txt',
          mode: GitFileMode.regularFile,
          objectId: blobId,
          size: 12,
        ),
      ],
    );
    await repository.writeIndex(index);
    final readBack = await repository.readIndex();
    expect(readBack.entries.single.path, 'src/file.txt');
    expect(readBack.entries.single.objectId, blobId);
    expect(readBack.entries.single.size, 12);

    final indexLock = File('${temporaryDirectory.path}/.git/index.lock');
    await indexLock.create();
    await expectLater(
      repository.writeIndex(index),
      throwsA(isA<GitIndexLockException>()),
    );
    await indexLock.delete();
  });

  test('native Git reads and writes v4 repository indexes', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    final firstBlobId = await repository.writeObject(
      GitBlob.text('first indexed file'),
    );
    final secondBlobId = await repository.writeObject(
      GitBlob.text('second indexed file'),
    );
    final commonPath = List.filled(140, 'x').join();
    await repository.writeIndex(
      GitIndex(
        version: 4,
        entries: [
          GitIndexEntry(
            path: 'src/first.txt',
            mode: GitFileMode.regularFile,
            objectId: firstBlobId,
          ),
          GitIndexEntry(
            path: 'src/second.txt',
            mode: GitFileMode.regularFile,
            objectId: secondBlobId,
          ),
          GitIndexEntry(
            path: '$commonPath/first.txt',
            mode: GitFileMode.regularFile,
            objectId: firstBlobId,
          ),
          GitIndexEntry(
            path: '$commonPath/second.txt',
            mode: GitFileMode.regularFile,
            objectId: secondBlobId,
          ),
        ],
      ),
    );
    final listing = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'ls-files',
      '--stage',
    ]);
    expect(listing.exitCode, 0, reason: '${listing.stderr}');
    expect(listing.stdout, contains('src/first.txt'));
    expect(listing.stdout, contains('src/second.txt'));
    expect(listing.stdout, contains('$commonPath/first.txt'));
    expect(listing.stdout, contains('$commonPath/second.txt'));

    final setVersion = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'update-index',
      '--index-version',
      '4',
    ]);
    expect(setVersion.exitCode, 0, reason: '${setVersion.stderr}');
    final writeTree = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'write-tree',
    ]);
    expect(writeTree.exitCode, 0, reason: '${writeTree.stderr}');
    final gitWrittenIndex = await repository.readIndex();
    expect(gitWrittenIndex.version, 4);
    expect(gitWrittenIndex.entries.map((entry) => entry.path), [
      'src/first.txt',
      'src/second.txt',
      '$commonPath/first.txt',
      '$commonPath/second.txt',
    ]);
    expect(
      gitWrittenIndex.extensions.map((extension) => extension.signature),
      contains('TREE'),
    );
    await repository.writeIndex(gitWrittenIndex);
    final reread = await repository.readIndex();
    expect(reread.encode(), gitWrittenIndex.encode());
    final rewrittenListing = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'ls-files',
      '--stage',
    ]);
    expect(rewrittenListing.exitCode, 0, reason: '${rewrittenListing.stderr}');
  }, skip: nativeGitSkip);

  test('stages, unstages, and restores paths from HEAD', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final headBlobId = await repository.writeObject(
      GitBlob.text('from HEAD\n'),
    );
    final headTreeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'file.txt',
            mode: GitFileMode.regularFile,
            objectId: headBlobId,
          ),
        ],
      ),
    );
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    await repository.createCommit(
      GitCommit(
        treeId: headTreeId,
        author: signature,
        committer: signature,
        message: 'initial commit\n',
      ),
      updateRef: 'refs/heads/main',
    );
    final workingFile = File('${temporaryDirectory.path}/file.txt');
    await workingFile.writeAsString('modified in worktree\n');

    await repository.stage('file.txt');
    final stagedEntry = (await repository.readIndex()).entries.single;
    expect(stagedEntry.path, 'file.txt');
    expect(stagedEntry.objectId, isNot(headBlobId));
    expect(
      (await repository.requireBlob(stagedEntry.objectId)).text,
      'modified in worktree\n',
    );

    await repository.unstage('file.txt');
    expect((await repository.readIndex()).entries.single.objectId, headBlobId);

    final addedFile = File('${temporaryDirectory.path}/new.txt');
    await addedFile.writeAsString('new file');
    await repository.stage('new.txt');
    expect((await repository.readIndex()).entries.map((entry) => entry.path), [
      'file.txt',
      'new.txt',
    ]);
    await repository.unstage('new.txt');
    expect((await repository.readIndex()).entries.map((entry) => entry.path), [
      'file.txt',
    ]);

    await workingFile.delete();
    await repository.stage('file.txt');
    expect((await repository.readIndex()).entries, isEmpty);
    await repository.unstage('file.txt');
    expect((await repository.readIndex()).entries.single.objectId, headBlobId);

    final nestedFile = File(
      '${temporaryDirectory.path}/folder/nested/data.txt',
    );
    await nestedFile.parent.create(recursive: true);
    await nestedFile.writeAsString('nested');
    await repository.stage('folder');
    expect((await repository.readIndex()).entries.map((entry) => entry.path), [
      'file.txt',
      'folder/nested/data.txt',
    ]);
  });

  test('ignore rules filter status and directory staging', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    await File('${temporaryDirectory.path}/.gitignore')
        .writeAsString('*.log\n/cache/\n!keep.log\n');
    await Directory('${temporaryDirectory.path}/.git/info').create();
    await File('${temporaryDirectory.path}/.git/info/exclude')
        .writeAsString('private.bin\n');
    await File('${temporaryDirectory.path}/ignored.log')
        .writeAsString('ignored');
    await File('${temporaryDirectory.path}/keep.log').writeAsString('keep');
    await File('${temporaryDirectory.path}/private.bin')
        .writeAsString('private');
    await File('${temporaryDirectory.path}/cache/data.txt')
        .create(recursive: true)
        .then((file) => file.writeAsString('cached'));
    await File('${temporaryDirectory.path}/nested/.gitignore')
        .create(recursive: true)
        .then((file) => file.writeAsString('*.tmp\n!keep.tmp\n'));
    await File('${temporaryDirectory.path}/nested/skip.tmp')
        .writeAsString('skip');
    await File('${temporaryDirectory.path}/nested/keep.tmp')
        .writeAsString('keep');

    final statusPaths = (await repository.status()).entries
        .map((entry) => entry.path)
        .toSet();
    expect(statusPaths, contains('keep.log'));
    expect(statusPaths, contains('nested/keep.tmp'));
    expect(statusPaths, isNot(contains('ignored.log')));
    expect(statusPaths, isNot(contains('private.bin')));
    expect(statusPaths, isNot(contains('cache/data.txt')));
    expect(statusPaths, isNot(contains('nested/skip.tmp')));

    await repository.stage('ignored.log');
    expect((await repository.readIndex()).entries, isEmpty);
    await repository.stage('nested');
    final stagedPaths = (await repository.readIndex()).entries
        .map((entry) => entry.path)
        .toSet();
    expect(stagedPaths, contains('nested/.gitignore'));
    expect(stagedPaths, contains('nested/keep.tmp'));
    expect(stagedPaths, isNot(contains('nested/skip.tmp')));
  });

  test(
    'ignore patterns support anchoring, globstar, and character classes',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      await File('${temporaryDirectory.path}/.gitignore')
          .writeAsString('/root-only.txt\n**/deep?.[ch]\ndata[0-9].txt\n');
      await File('${temporaryDirectory.path}/root-only.txt').writeAsString('x');
      await File('${temporaryDirectory.path}/nested/root-only.txt')
          .create(recursive: true)
          .then((file) => file.writeAsString('visible'));
      await File('${temporaryDirectory.path}/src/deep1.c')
          .create(recursive: true)
          .then((file) => file.writeAsString('ignored'));
      await File('${temporaryDirectory.path}/src/nested/deep2.h')
          .create(recursive: true)
          .then((file) => file.writeAsString('ignored'));
      await File('${temporaryDirectory.path}/data7.txt')
          .writeAsString('ignored');

      final paths = (await repository.status()).entries
          .map((entry) => entry.path)
          .toSet();
      expect(paths, contains('nested/root-only.txt'));
      expect(paths, isNot(contains('root-only.txt')));
      expect(paths, isNot(contains('src/deep1.c')));
      expect(paths, isNot(contains('src/nested/deep2.h')));
      expect(paths, isNot(contains('data7.txt')));
    },
  );

  test('tracked files remain visible and stageable when ignored', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final file = File('${temporaryDirectory.path}/tracked.txt');
    await file.writeAsString('first');
    await repository.stage('tracked.txt');
    await File('${temporaryDirectory.path}/.gitignore')
        .writeAsString('tracked.txt\n');

    var status = await repository.status();
    expect(status.entries.map((entry) => entry.path), contains('tracked.txt'));
    await file.writeAsString('updated');
    status = await repository.status();
    expect(
      status.entries
          .singleWhere((entry) => entry.path == 'tracked.txt')
          .unstaged,
      GitStatusChange.modified,
    );
    await repository.stage('tracked.txt');
    final entry = (await repository.readIndex()).entries.single;
    expect((await repository.requireBlob(entry.objectId)).text, 'updated');
  });

  test('rejects ignored untracked checkout collisions', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final blobId = await repository.writeObject(GitBlob.text('from commit'));
    final treeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'target.txt',
            mode: GitFileMode.regularFile,
            objectId: blobId,
          ),
        ],
      ),
    );
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    final commitId = await repository.createCommit(
      GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'checkout target\n',
      ),
    );
    await File('${temporaryDirectory.path}/.gitignore')
        .writeAsString('.gitignore\ntarget.txt\n');
    final target = File('${temporaryDirectory.path}/target.txt');
    await target.writeAsString('keep me');
    expect((await repository.status()).isClean, isTrue);

    await expectLater(
      repository.checkout(commitId),
      throwsA(isA<GitWorktreeConflictException>()),
    );
    expect(await target.readAsString(), 'keep me');
  });

  test('checkout preserves executable file modes on Unix', () async {
    if (Platform.isWindows) return;
    final permissionProbe = File('${temporaryDirectory.path}/chmod-probe');
    await permissionProbe.writeAsString('probe');
    if (!await _tryChmod(['+x', permissionProbe.path])) return;
    await permissionProbe.delete();
    final repository = await GitRepository.init(temporaryDirectory);
    final blobId = await repository.writeObject(GitBlob.text('#!/bin/sh\n'));
    final treeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'run.sh',
            mode: GitFileMode.executableFile,
            objectId: blobId,
          ),
        ],
      ),
    );
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    final commitId = await repository.createCommit(
      GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'executable checkout\n',
      ),
    );

    await repository.checkout(commitId);
    final stat = File('${temporaryDirectory.path}/run.sh').statSync();
    expect(stat.mode & 0x49, isNot(0));
  });

  test('native staging writes an index readable by Git', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    final file = File('${temporaryDirectory.path}/native.txt');
    await file.writeAsString('staged with the native backend\n');

    await repository.stage('native.txt');
    final index = await repository.readIndex();
    expect(index.entries.single.path, 'native.txt');
    final listing = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'ls-files',
      '--stage',
    ]);
    expect(listing.exitCode, 0, reason: '${listing.stderr}');
    expect(listing.stdout, contains(index.entries.single.objectId.hex));

    await repository.unstage('native.txt');
    expect((await repository.readIndex()).entries, isEmpty);
  }, skip: nativeGitSkip);

  test('stages executable files and symlinks with Git modes', () async {
    if (Platform.isWindows) return;
    final repository = await GitRepository.init(temporaryDirectory);
    final executable = File('${temporaryDirectory.path}/run.sh');
    await executable.writeAsString('#!/bin/sh\n');
    final canChmod = await _tryChmod(['+x', executable.path]);

    await repository.stage('run.sh');
    final executableEntry = (await repository.readIndex()).entries.single;
    expect(
      executableEntry.mode,
      canChmod ? GitFileMode.executableFile : GitFileMode.regularFile,
    );

    if (canChmod) {
      await repository.setConfig('core.filemode', 'false');
      expect(await _tryChmod(['-x', executable.path]), isTrue);
      await repository.stage('run.sh');
      expect(
        (await repository.readIndex()).entries.single.mode,
        GitFileMode.executableFile,
      );
    }

    final link = Link('${temporaryDirectory.path}/link');
    await link.create('run.sh');
    await repository.stage('link');
    final linkEntry = (await repository.readIndex()).entries.singleWhere(
      (entry) => entry.path == 'link',
    );
    expect(linkEntry.mode, GitFileMode.symbolicLink);
    expect((await repository.requireBlob(linkEntry.objectId)).text, 'run.sh');
  });

  test(
    'rejects unsafe paths, symlink parents, and bare repositories',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      for (final path in [
        '../outside',
        '/absolute',
        'folder/../outside',
        'folder/./file',
        'folder//file',
        '.git/config',
        '',
      ]) {
        await expectLater(repository.stage(path), throwsArgumentError);
      }

      final outside = Directory('${temporaryDirectory.path}_outside');
      await outside.create();
      addTearDown(() async {
        if (outside.existsSync()) await outside.delete(recursive: true);
      });
      final outsideFile = File('${outside.path}/file.txt');
      await outsideFile.writeAsString('outside');
      await Link('${temporaryDirectory.path}/escape').create(outside.path);
      await expectLater(
        repository.stage('escape/file.txt'),
        throwsArgumentError,
      );

      final bareDirectory = Directory('${temporaryDirectory.path}/bare');
      await Directory('${bareDirectory.path}/objects').create(recursive: true);
      await File('${bareDirectory.path}/HEAD')
          .writeAsString('ref: refs/heads/main\n');
      final bareRepository = await GitRepository.open(bareDirectory);
      await expectLater(
        bareRepository.stage('file.txt'),
        throwsA(isA<UnsupportedGitFormatException>()),
      );
    },
  );

  test(
    'reports staged, unstaged, untracked, deleted, and renamed paths',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      const renameContent = 'rename candidate\n';
      final renameBlobId = await repository.writeObject(
        GitBlob.text(renameContent),
      );
      final originalBlobId = await repository.writeObject(
        GitBlob.text('original\n'),
      );
      final deletedBlobId = await repository.writeObject(
        GitBlob.text('delete me\n'),
      );
      final headTreeId = await repository.writeObject(
        GitTree(
          entries: [
            GitTreeEntry(
              name: 'delete.txt',
              mode: GitFileMode.regularFile,
              objectId: deletedBlobId,
            ),
            GitTreeEntry(
              name: 'modify.txt',
              mode: GitFileMode.regularFile,
              objectId: originalBlobId,
            ),
            GitTreeEntry(
              name: 'oldname.txt',
              mode: GitFileMode.regularFile,
              objectId: renameBlobId,
            ),
          ],
        ),
      );
      final signature = GitSignature(
        name: 'Dart Git',
        email: 'dart@example.test',
        timestamp: DateTime.utc(2024),
        timezone: '+0000',
      );
      await repository.createCommit(
        GitCommit(
          treeId: headTreeId,
          author: signature,
          committer: signature,
          message: 'status base\n',
        ),
        updateRef: 'refs/heads/main',
      );
      await repository.writeIndex(
        GitIndex(
          entries: [
            GitIndexEntry(
              path: 'delete.txt',
              mode: GitFileMode.regularFile,
              objectId: deletedBlobId,
            ),
            GitIndexEntry(
              path: 'modify.txt',
              mode: GitFileMode.regularFile,
              objectId: originalBlobId,
            ),
            GitIndexEntry(
              path: 'oldname.txt',
              mode: GitFileMode.regularFile,
              objectId: renameBlobId,
            ),
          ],
        ),
      );
      await File('${temporaryDirectory.path}/delete.txt')
          .writeAsString('delete me\n');
      await File('${temporaryDirectory.path}/modify.txt')
          .writeAsString('original\n');
      await File('${temporaryDirectory.path}/oldname.txt')
          .writeAsString(renameContent);
      expect((await repository.status()).isClean, isTrue);

      await File('${temporaryDirectory.path}/modify.txt')
          .writeAsString('modified\n');
      var status = await repository.status();
      expect(status.entries.single.path, 'modify.txt');
      expect(status.entries.single.unstaged, GitStatusChange.modified);

      await repository.stage('modify.txt');
      await File('${temporaryDirectory.path}/modify.txt')
          .writeAsString('modified again\n');
      await File('${temporaryDirectory.path}/untracked.txt')
          .writeAsString('untracked\n');
      status = await repository.status();
      final modifiedStatus = status.entries.singleWhere(
        (entry) => entry.path == 'modify.txt',
      );
      expect(modifiedStatus.staged, GitStatusChange.modified);
      expect(modifiedStatus.unstaged, GitStatusChange.modified);
      expect(
        status.entries
            .singleWhere((entry) => entry.path == 'untracked.txt')
            .unstaged,
        GitStatusChange.untracked,
      );

      await repository.stage('untracked.txt');
      await File('${temporaryDirectory.path}/delete.txt').delete();
      await repository.stage('delete.txt');
      await File('${temporaryDirectory.path}/oldname.txt')
          .rename('${temporaryDirectory.path}/renamed.txt');
      await repository.stage('oldname.txt');
      await repository.stage('renamed.txt');

      status = await repository.status();
      expect(status.hasStagedChanges, isTrue);
      expect(status.hasUnstagedChanges, isTrue);
      expect(
        status.entries
            .singleWhere((entry) => entry.path == 'delete.txt')
            .staged,
        GitStatusChange.deleted,
      );
      expect(
        status.entries
            .singleWhere((entry) => entry.path == 'untracked.txt')
            .staged,
        GitStatusChange.added,
      );
      final renameStatus = status.entries.singleWhere(
        (entry) => entry.path == 'renamed.txt',
      );
      expect(renameStatus.staged, GitStatusChange.renamed);
      expect(renameStatus.oldPath, 'oldname.txt');
      expect(
        status.entries.any((entry) => entry.path == 'oldname.txt'),
        isFalse,
      );
    },
  );

  test('diffs trees, index, and worktree with binary detection', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final oldTextId = await repository.writeObject(GitBlob.text('before\n'));
    final oldBinaryId = await repository.writeObject(GitBlob([0, 1, 2]));
    final deletedId = await repository.writeObject(GitBlob.text('delete\n'));
    final oldTreeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'binary.bin',
            mode: GitFileMode.regularFile,
            objectId: oldBinaryId,
          ),
          GitTreeEntry(
            name: 'deleted.txt',
            mode: GitFileMode.regularFile,
            objectId: deletedId,
          ),
          GitTreeEntry(
            name: 'text.txt',
            mode: GitFileMode.regularFile,
            objectId: oldTextId,
          ),
        ],
      ),
    );
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    final oldCommitId = await repository.createCommit(
      GitCommit(
        treeId: oldTreeId,
        author: signature,
        committer: signature,
        message: 'before diff\n',
      ),
      updateRef: 'refs/heads/main',
    );

    final newTextId = await repository.writeObject(GitBlob.text('after\n'));
    final newBinaryId = await repository.writeObject(GitBlob([0, 9, 8]));
    final addedId = await repository.writeObject(GitBlob.text('added\n'));
    final newTreeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'added.txt',
            mode: GitFileMode.regularFile,
            objectId: addedId,
          ),
          GitTreeEntry(
            name: 'binary.bin',
            mode: GitFileMode.regularFile,
            objectId: newBinaryId,
          ),
          GitTreeEntry(
            name: 'text.txt',
            mode: GitFileMode.regularFile,
            objectId: newTextId,
          ),
        ],
      ),
    );
    final newCommitId = await repository.createCommit(
      GitCommit(
        treeId: newTreeId,
        author: signature,
        committer: signature,
        message: 'after diff\n',
        parentIds: [oldCommitId],
      ),
    );

    final treeDiff = await repository.diffTrees(oldTreeId, newTreeId);
    final commitDiff = await repository.diffCommits(oldCommitId, newCommitId);
    expect(treeDiff.entries.map((entry) => entry.path), [
      'added.txt',
      'binary.bin',
      'deleted.txt',
      'text.txt',
    ]);
    expect(commitDiff.entries.map((entry) => entry.path), [
      'added.txt',
      'binary.bin',
      'deleted.txt',
      'text.txt',
    ]);
    expect(treeDiff.entries[0].change, GitDiffChange.added);
    expect(treeDiff.entries[1].isBinary, isTrue);
    expect(treeDiff.entries[2].change, GitDiffChange.deleted);
    expect(treeDiff.entries[3].change, GitDiffChange.modified);
    expect(treeDiff.entries[3].isBinary, isFalse);
    expect(treeDiff.toPatch, throwsUnsupportedError);

    await repository.writeIndex(
      GitIndex(
        entries: [
          GitIndexEntry(
            path: 'added.txt',
            mode: GitFileMode.regularFile,
            objectId: addedId,
          ),
          GitIndexEntry(
            path: 'binary.bin',
            mode: GitFileMode.regularFile,
            objectId: newBinaryId,
          ),
          GitIndexEntry(
            path: 'text.txt',
            mode: GitFileMode.regularFile,
            objectId: newTextId,
          ),
        ],
      ),
    );
    final indexDiff = await repository.diffIndex();
    expect(indexDiff.entries.map((entry) => entry.path), [
      'added.txt',
      'binary.bin',
      'deleted.txt',
      'text.txt',
    ]);
    expect(indexDiff.entries[1].isBinary, isTrue);

    await File('${temporaryDirectory.path}/added.txt').writeAsString('added\n');
    await File('${temporaryDirectory.path}/binary.bin').writeAsBytes([0, 9, 8]);
    await File('${temporaryDirectory.path}/text.txt').writeAsString('after\n');
    expect((await repository.diffWorktree()).isEmpty, isTrue);
    await File('${temporaryDirectory.path}/text.txt')
        .writeAsString('worktree edit\n');
    await File('${temporaryDirectory.path}/untracked.txt')
        .writeAsString('untracked\n');
    final worktreeDiff = await repository.diffWorktree();
    expect(worktreeDiff.entries.map((entry) => entry.path), ['text.txt']);
    final withUntracked = await repository.diffWorktree(includeUntracked: true);
    expect(withUntracked.entries.map((entry) => entry.path), [
      'text.txt',
      'untracked.txt',
    ]);
    expect(withUntracked.entries.last.change, GitDiffChange.added);
  });

  test('generates and applies reversible text patches safely', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final oldText = GitBlob.text('before\n');
    final deleted = GitBlob.text('remove me\n');
    final oldTextId = await repository.writeObject(oldText);
    final deletedId = await repository.writeObject(deleted);
    final oldTreeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'deleted.txt',
            mode: GitFileMode.regularFile,
            objectId: deletedId,
          ),
          GitTreeEntry(
            name: 'message.txt',
            mode: GitFileMode.regularFile,
            objectId: oldTextId,
          ),
        ],
      ),
    );
    final newText = GitBlob.text('after\nwithout final newline');
    final added = GitBlob.text('new file\n');
    final newTextId = await repository.writeObject(newText);
    final addedId = await repository.writeObject(added);
    final newTreeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'added.txt',
            mode: GitFileMode.regularFile,
            objectId: addedId,
          ),
          GitTreeEntry(
            name: 'message.txt',
            mode: GitFileMode.regularFile,
            objectId: newTextId,
          ),
        ],
      ),
    );
    final patch = (await repository.diffTrees(oldTreeId, newTreeId)).toPatch();
    expect(patch, contains(r'\ No newline at end of file'));

    final message = File('${temporaryDirectory.path}/message.txt');
    final removed = File('${temporaryDirectory.path}/deleted.txt');
    await message.writeAsString(oldText.text);
    await removed.writeAsString('incorrect preimage');
    await expectLater(
      repository.applyPatch(patch),
      throwsA(isA<GitWorktreeConflictException>()),
    );
    expect(await message.readAsString(), oldText.text);
    expect(File('${temporaryDirectory.path}/added.txt').existsSync(), isFalse);

    await removed.writeAsString(deleted.text);
    await repository.applyPatch(patch);
    expect(await message.readAsString(), newText.text);
    expect(
      await File('${temporaryDirectory.path}/added.txt').readAsString(),
      added.text,
    );
    expect(removed.existsSync(), isFalse);
    expect((await repository.readIndex()).entries, isEmpty);

    await repository.applyPatch(patch, reverse: true);
    expect(await message.readAsString(), oldText.text);
    expect(await removed.readAsString(), deleted.text);
    expect(File('${temporaryDirectory.path}/added.txt').existsSync(), isFalse);
    await expectLater(
      repository.applyPatch(
        [
          '--- a/../outside',
          '+++ b/../outside',
          '@@ -1,1 +1,1 @@',
          '-old',
          '+new',
        ].join(String.fromCharCode(10)),
      ),
      throwsArgumentError,
    );
  });

  test(
    'checkout and reset update snapshots but refuse to overwrite changes',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      final firstBlobId = await repository.writeObject(GitBlob.text('first\n'));
      final firstTreeId = await repository.writeObject(
        GitTree(
          entries: [
            GitTreeEntry(
              name: 'file.txt',
              mode: GitFileMode.regularFile,
              objectId: firstBlobId,
            ),
          ],
        ),
      );
      final signature = GitSignature(
        name: 'Dart Git',
        email: 'dart@example.test',
        timestamp: DateTime.utc(2024),
        timezone: '+0000',
      );
      final firstCommitId = await repository.createCommit(
        GitCommit(
          treeId: firstTreeId,
          author: signature,
          committer: signature,
          message: 'first snapshot\n',
        ),
      );
      final secondBlobId = await repository.writeObject(
        GitBlob.text('second\n'),
      );
      final secondTreeId = await repository.writeObject(
        GitTree(
          entries: [
            GitTreeEntry(
              name: 'file.txt',
              mode: GitFileMode.regularFile,
              objectId: secondBlobId,
            ),
          ],
        ),
      );
      final secondCommitId = await repository.createCommit(
        GitCommit(
          treeId: secondTreeId,
          author: signature,
          committer: signature,
          message: 'second snapshot\n',
          parentIds: [firstCommitId],
        ),
      );
      await repository.createRef('refs/heads/feature', firstCommitId);
      await repository.checkoutBranch('feature');

      final file = File('${temporaryDirectory.path}/file.txt');
      expect(await file.readAsString(), 'first\n');
      expect(
        (await repository.readIndex()).entries.single.objectId,
        firstBlobId,
      );
      expect((await repository.readHead()).target, 'refs/heads/feature');
      expect((await repository.status()).isClean, isTrue);

      await file.writeAsString('local edit\n');
      await File('${temporaryDirectory.path}/untracked.txt')
          .writeAsString('keep');
      await expectLater(
        repository.checkout(secondCommitId),
        throwsA(isA<GitWorktreeConflictException>()),
      );
      await expectLater(
        repository.reset(secondCommitId),
        throwsA(isA<GitWorktreeConflictException>()),
      );
      expect(await file.readAsString(), 'local edit\n');
      expect(await repository.readRef('refs/heads/feature'), firstCommitId);

      await file.writeAsString('first\n');
      await File('${temporaryDirectory.path}/untracked.txt').delete();
      await repository.reset(secondCommitId);
      expect(await file.readAsString(), 'second\n');
      expect(await repository.readRef('refs/heads/feature'), secondCommitId);
      expect((await repository.readHead()).target, 'refs/heads/feature');
      expect((await repository.status()).isClean, isTrue);

      await repository.checkout(firstCommitId);
      expect(await file.readAsString(), 'first\n');
      expect((await repository.readHead()).isDetached, isTrue);
      await expectLater(
        repository.reset(secondCommitId),
        throwsA(isA<UnsupportedGitFormatException>()),
      );
    },
  );

  test('native checkout creates a Git-readable worktree and index', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    final blobId = await repository.writeObject(
      GitBlob.text('native checkout\n'),
    );
    final treeId = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'native.txt',
            mode: GitFileMode.regularFile,
            objectId: blobId,
          ),
        ],
      ),
    );
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    final commitId = await repository.createCommit(
      GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'native checkout\n',
      ),
    );
    await repository.createRef('refs/heads/native-branch', commitId);
    await repository.checkoutBranch('native-branch');

    final file = File('${temporaryDirectory.path}/native.txt');
    expect(await file.readAsString(), 'native checkout\n');
    final gitStatus = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'status',
      '--porcelain',
    ]);
    expect(gitStatus.exitCode, 0, reason: '${gitStatus.stderr}');
    expect(gitStatus.stdout, isEmpty);
  }, skip: nativeGitSkip);

  test('reports unmerged index entries as conflicts', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final firstId = await repository.writeObject(GitBlob.text('ours'));
    final secondId = await repository.writeObject(GitBlob.text('theirs'));
    await repository.writeIndex(
      GitIndex(
        entries: [
          GitIndexEntry(
            path: 'conflict.txt',
            mode: GitFileMode.regularFile,
            objectId: firstId,
            stage: 2,
          ),
          GitIndexEntry(
            path: 'conflict.txt',
            mode: GitFileMode.regularFile,
            objectId: secondId,
            stage: 3,
          ),
        ],
      ),
    );

    final status = await repository.status();
    expect(status.entries.single.path, 'conflict.txt');
    expect(status.entries.single.staged, GitStatusChange.conflicted);
    await expectLater(
      repository.diffIndex(),
      throwsA(isA<UnsupportedGitFormatException>()),
    );
  });

  test('native status reports index and worktree changes', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    await File('${temporaryDirectory.path}/native.txt')
        .writeAsString('content');
    expect((await repository.status()).entries.single.isUntracked, isTrue);

    await repository.stage('native.txt');
    final status = await repository.status();
    expect(status.entries.single.staged, GitStatusChange.added);
    expect(status.entries.single.unstaged, isNull);
  }, skip: nativeGitSkip);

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

  test('reads a repository and configuration created by native Git', () async {
    final nativeRepositoryDirectory = Directory(
      '${temporaryDirectory.path}/native_repo',
    );
    await nativeRepositoryDirectory.create();
    final initResult = await Process.run('git', [
      'init',
      '--quiet',
      nativeRepositoryDirectory.path,
    ]);
    expect(initResult.exitCode, 0, reason: '${initResult.stderr}');

    Future<String> runGit(List<String> arguments) async {
      final result = await Process.run('git', [
        '-C',
        nativeRepositoryDirectory.path,
        ...arguments,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return (result.stdout as String).trim();
    }

    await runGit(['symbolic-ref', 'HEAD', 'refs/heads/main']);
    await runGit(['config', 'user.name', 'Git "Fixture"']);
    await runGit(['config', 'user.email', 'git@example.test']);
    await runGit([
      'config',
      'remote.origin.url',
      'https://example.test/native-fixture',
    ]);
    await File('${nativeRepositoryDirectory.path}/README.md')
        .writeAsString('Created by native Git\n');
    await runGit(['add', 'README.md']);
    await runGit(['commit', '--quiet', '-m', 'fixture commit']);
    await runGit(['tag', '-a', 'v1.0.0', '-m', 'fixture tag']);

    final commitId = GitObjectId.parse(await runGit(['rev-parse', 'HEAD']));
    final treeId = GitObjectId.parse(
      await runGit(['rev-parse', 'HEAD^{tree}']),
    );
    final blobId = GitObjectId.parse(
      await runGit(['rev-parse', 'HEAD:README.md']),
    );
    final tagId = GitObjectId.parse(
      await runGit(['rev-parse', 'refs/tags/v1.0.0']),
    );
    final repository = await GitRepository.open(nativeRepositoryDirectory);

    final blob = await repository.requireTypedObject(blobId);
    final tree = await repository.requireTypedObject(treeId);
    final commit = await repository.requireTypedObject(commitId);
    final tag = await repository.requireTypedObject(tagId);
    expect(blob, isA<GitBlob>());
    expect((blob as GitBlob).text, 'Created by native Git\n');
    expect(tree, isA<GitTree>());
    expect(commit, isA<GitCommit>());
    expect(tag, isA<GitTag>());
    expect((commit as GitCommit).treeId, treeId);
    expect((tag as GitTag).objectId, commitId);
    expect(await repository.getConfig('user.name'), 'Git "Fixture"');
    expect(
      await repository.getConfig('remote.origin.url'),
      'https://example.test/native-fixture',
    );

    await repository.setConfig('user.name', 'Updated "by Dart"');
    expect(await runGit(['config', '--get', 'user.name']), 'Updated "by Dart"');

    const branch = 'refs/heads/reference-api-test';
    await repository.createRef(branch, commitId);
    expect(await repository.readRef(branch), commitId);
    await repository.updateRef(branch, treeId, expectedOld: commitId);
    expect(GitObjectId.parse(await runGit(['rev-parse', branch])), treeId);
    expect(await repository.deleteRef(branch, expectedOld: treeId), isTrue);
    expect(await repository.readRef(branch), isNull);

    final head = await repository.readHead();
    expect(head.target, 'refs/heads/main');
    expect(head.objectId, commitId);
    await repository.setHeadDetached(commitId);
    final detachedHead = await repository.readHead();
    expect(detachedHead.isDetached, isTrue);
    expect(detachedHead.objectId, commitId);
    await repository.setHeadSymbolic('refs/heads/main');
    expect((await repository.readHead()).target, 'refs/heads/main');
  }, skip: nativeGitSkip);

  test('reads, creates, updates, and deletes loose refs safely', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final firstId = await repository.writeObject(GitBlob.text('first'));
    final secondId = await repository.writeObject(GitBlob.text('second'));
    const reference = 'refs/heads/topic';

    expect(await repository.readRef(reference), isNull);
    await repository.createRef(reference, firstId);
    expect(await repository.readRef(reference), firstId);
    await expectLater(
      repository.createRef(reference, secondId),
      throwsA(isA<GitReferenceConflictException>()),
    );
    await expectLater(
      repository.updateRef(reference, secondId, expectedOld: secondId),
      throwsA(isA<GitReferenceConflictException>()),
    );

    await repository.updateRef(reference, secondId, expectedOld: firstId);
    expect(await repository.readRef(reference), secondId);
    await expectLater(
      repository.deleteRef(reference, expectedOld: firstId),
      throwsA(isA<GitReferenceConflictException>()),
    );
    expect(
      await repository.deleteRef(reference, expectedOld: secondId),
      isTrue,
    );
    expect(await repository.readRef(reference), isNull);
    expect(await repository.deleteRef(reference), isFalse);
    await expectLater(
      repository.updateRef(reference, firstId),
      throwsA(isA<GitReferenceNotFoundException>()),
    );
    await expectLater(
      repository.readRef('refs/heads/../outside'),
      throwsA(isA<GitReferenceFormatException>()),
    );
  });

  test('finds merge bases and plans path-level three-way merges', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    Future<GitObjectId> writeTree(Map<String, GitObjectId> blobs) =>
        repository.writeObject(
          GitTree(
            entries: [
              for (final entry in blobs.entries)
                GitTreeEntry(
                  name: entry.key,
                  mode: GitFileMode.regularFile,
                  objectId: entry.value,
                ),
            ],
          ),
        );
    Future<GitObjectId> writeCommit(
      GitObjectId treeId,
      String message, {
      List<GitObjectId> parents = const [],
    }) => repository.createCommit(
      GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: message,
        parentIds: parents,
      ),
    );

    final baseBlob = await repository.writeObject(GitBlob.text('base\n'));
    final sharedBase = await repository.writeObject(
      GitBlob.text('shared base\n'),
    );
    final baseTree = await writeTree({
      'base.txt': baseBlob,
      'shared.txt': sharedBase,
    });
    final baseCommit = await repository.createCommit(
      GitCommit(
        treeId: baseTree,
        author: signature,
        committer: signature,
        message: 'base\n',
      ),
      updateRef: 'refs/heads/main',
    );

    final oursBlob = await repository.writeObject(GitBlob.text('ours\n'));
    final sharedOurs = await repository.writeObject(
      GitBlob.text('ours changed shared\n'),
    );
    final oursTree = await writeTree({
      'base.txt': baseBlob,
      'ours.txt': oursBlob,
      'shared.txt': sharedOurs,
    });
    final oursCommit = await writeCommit(
      oursTree,
      'ours\n',
      parents: [baseCommit],
    );

    final theirsBlob = await repository.writeObject(GitBlob.text('theirs\n'));
    final sharedTheirs = await repository.writeObject(
      GitBlob.text('theirs changed shared\n'),
    );
    final theirsTree = await writeTree({
      'base.txt': baseBlob,
      'shared.txt': sharedTheirs,
      'theirs.txt': theirsBlob,
    });
    final theirsCommit = await writeCommit(
      theirsTree,
      'theirs\n',
      parents: [baseCommit],
    );

    expect(await repository.mergeBase(oursCommit, theirsCommit), baseCommit);
    expect(await repository.mergeBase(oursCommit, oursCommit), oursCommit);
    final plan = await repository.planMerge(oursCommit, theirsCommit);
    expect(plan.baseCommitId, baseCommit);
    expect(plan.entries.map((entry) => entry.path), [
      'base.txt',
      'ours.txt',
      'theirs.txt',
    ]);
    expect(plan.conflicts, hasLength(1));
    expect(plan.conflicts.single.path, 'shared.txt');
    expect(plan.conflicts.single.baseEntry?.objectId, sharedBase);
    expect(plan.conflicts.single.oursEntry?.objectId, sharedOurs);
    expect(plan.conflicts.single.theirsEntry?.objectId, sharedTheirs);
    expect(plan.hasConflicts, isTrue);
    expect((await repository.readIndex()).entries, isEmpty);

    final cherryPick = await repository.planCherryPick(
      oursCommit,
      ontoCommitId: baseCommit,
    );
    expect(cherryPick.isClean, isTrue);
    expect(cherryPick.entries.map((entry) => entry.path), [
      'base.txt',
      'ours.txt',
      'shared.txt',
    ]);
    final revert = await repository.planRevert(
      oursCommit,
      ontoCommitId: oursCommit,
    );
    expect(revert.isClean, isTrue);
    expect(revert.entries.map((entry) => entry.path), [
      'base.txt',
      'shared.txt',
    ]);

    final nodeBlob = await repository.writeObject(GitBlob.text('file\n'));
    final childBlob = await repository.writeObject(GitBlob.text('child\n'));
    final nodeDirectory = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'child.txt',
            mode: GitFileMode.regularFile,
            objectId: childBlob,
          ),
        ],
      ),
    );
    final fileAtNode = await writeTree({'node': nodeBlob});
    final directoryAtNode = await repository.writeObject(
      GitTree(
        entries: [
          GitTreeEntry(
            name: 'node',
            mode: GitFileMode.directory,
            objectId: nodeDirectory,
          ),
        ],
      ),
    );
    final fileCommit = await writeCommit(
      fileAtNode,
      'file at node\n',
      parents: [baseCommit],
    );
    final directoryCommit = await writeCommit(
      directoryAtNode,
      'directory at node\n',
      parents: [baseCommit],
    );
    final shapeConflict = await repository.planMerge(
      fileCommit,
      directoryCommit,
    );
    expect(shapeConflict.conflicts.map((conflict) => conflict.path), [
      'node',
      'node/child.txt',
    ]);

    final unrelatedTree = await writeTree({});
    final unrelatedCommit = await writeCommit(unrelatedTree, 'unrelated\n');
    expect(await repository.mergeBase(baseCommit, unrelatedCommit), isNull);
    await expectLater(
      repository.planMerge(baseCommit, unrelatedCommit),
      throwsA(isA<UnsupportedGitFormatException>()),
    );
  });

  test('mergeBase handles deep diamond merge graphs in linear time', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final treeId = await repository.writeObject(GitTree(entries: []));
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    Future<GitObjectId> writeCommit(
      String message, {
      List<GitObjectId> parents = const [],
    }) => repository.createCommit(
      GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: message,
        parentIds: parents,
      ),
    );

    var current = await writeCommit('root\n');
    for (var depth = 0; depth < 25; depth++) {
      final left = await writeCommit('left $depth\n', parents: [current]);
      final right = await writeCommit('right $depth\n', parents: [current]);
      current = await writeCommit('merge $depth\n', parents: [left, right]);
    }
    final branchA = await writeCommit('branch A\n', parents: [current]);
    final branchB = await writeCommit('branch B\n', parents: [current]);

    expect(await repository.mergeBase(branchA, branchB), current);
  });

  test('creates commits and updates refs with compare-and-swap', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final treeId = await repository.writeObject(GitTree(entries: []));
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    GitCommit commit(String message, {List<GitObjectId> parents = const []}) =>
        GitCommit(
          treeId: treeId,
          author: signature,
          committer: signature,
          message: message,
          parentIds: parents,
        );

    final firstCommit = commit('initial\n');
    final firstId = await repository.createCommit(
      firstCommit,
      updateRef: 'refs/heads/main',
    );
    expect(firstId, firstCommit.id);
    expect(await repository.resolveRef('HEAD'), firstId);

    final secondCommit = commit('second\n', parents: [firstId]);
    final secondId = await repository.createCommit(
      secondCommit,
      updateRef: 'refs/heads/main',
      expectedOld: firstId,
    );
    expect(secondId, secondCommit.id);
    expect(await repository.readRef('refs/heads/main'), secondId);
    final storedSecond = await repository.requireTypedObject(secondId);
    expect((storedSecond as GitCommit).parentIds, [firstId]);

    final staleCommit = commit('stale update\n', parents: [firstId]);
    await expectLater(
      repository.createCommit(
        staleCommit,
        updateRef: 'refs/heads/main',
        expectedOld: firstId,
      ),
      throwsA(isA<GitReferenceConflictException>()),
    );
    expect(await repository.readRef('refs/heads/main'), secondId);
    expect(await repository.readObject(staleCommit.id), isNotNull);

    Future<GitObjectId?> attemptConcurrentUpdate(GitCommit candidate) async {
      try {
        return await repository.createCommit(
          candidate,
          updateRef: 'refs/heads/main',
          expectedOld: secondId,
        );
      } on GitReferenceConflictException {
        return null;
      }
    }

    final concurrentCommits = [
      commit('concurrent A\n', parents: [secondId]),
      commit('concurrent B\n', parents: [secondId]),
    ];
    final concurrentResults = await Future.wait(
      concurrentCommits.map(attemptConcurrentUpdate),
    );
    final successfulUpdates = concurrentResults.whereType<GitObjectId>();
    expect(successfulUpdates, hasLength(1));
    expect(
      await repository.readRef('refs/heads/main'),
      successfulUpdates.single,
    );

    await expectLater(
      repository.createCommit(commit('invalid ref\n'), updateRef: 'bad-name'),
      throwsA(isA<GitReferenceFormatException>()),
    );
    await expectLater(
      repository.createCommit(
        commit('expected old without ref\n'),
        expectedOld: firstId,
      ),
      throwsArgumentError,
    );
  });

  test('walks commit graphs and navigates trees and blobs', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    expect(await repository.walkHistory(), isEmpty);

    final blob = GitBlob.text('nested content\n');
    final blobId = await repository.writeObject(blob);
    final nestedTree = GitTree(
      entries: [
        GitTreeEntry(
          name: 'file.txt',
          mode: GitFileMode.regularFile,
          objectId: blobId,
        ),
      ],
    );
    final nestedTreeId = await repository.writeObject(nestedTree);
    final rootTree = GitTree(
      entries: [
        GitTreeEntry(
          name: 'README.md',
          mode: GitFileMode.regularFile,
          objectId: blobId,
        ),
        GitTreeEntry(
          name: 'src',
          mode: GitFileMode.directory,
          objectId: nestedTreeId,
        ),
      ],
    );
    final rootTreeId = await repository.writeObject(rootTree);
    final signature = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    Future<GitObjectId> create(
      String message, {
      List<GitObjectId> parents = const [],
    }) => repository.createCommit(
      GitCommit(
        treeId: rootTreeId,
        author: signature,
        committer: signature,
        message: message,
        parentIds: parents,
      ),
    );

    final rootId = await create('root\n');
    final leftId = await create('left\n', parents: [rootId]);
    final rightId = await create('right\n', parents: [rootId]);
    final mergeId = await create('merge\n', parents: [leftId, rightId]);

    expect(await repository.readCommit(mergeId), isA<GitCommit>());
    expect((await repository.requireCommit(mergeId)).parentIds, [
      leftId,
      rightId,
    ]);
    expect((await repository.readTree(rootTreeId))?.entries, hasLength(2));
    expect((await repository.requireBlob(blobId)).text, 'nested content\n');
    expect((await repository.readCommitTree(mergeId)).id, rootTreeId);
    final fileObject = await repository.readCommitPath(mergeId, 'src/file.txt');
    expect(fileObject, isA<GitBlob>());
    expect((fileObject as GitBlob?)?.text, 'nested content\n');
    expect(await repository.readCommitPath(mergeId, 'src/missing'), isNull);
    expect(await repository.readCommitPath(mergeId, ''), isA<GitTree>());
    await expectLater(
      repository.readCommitPath(mergeId, '../outside'),
      throwsArgumentError,
    );
    await expectLater(
      repository.readCommit(blobId),
      throwsA(isA<GitObjectFormatException>()),
    );
    expect(
      await repository.readCommitPath(mergeId, 'src/file.txt/child'),
      isNull,
    );

    expect(
      (await repository.walkHistory(start: mergeId)).map((commit) => commit.id),
      [mergeId, leftId, rootId, rightId],
    );
    expect(
      (await repository.walkHistory(
        start: mergeId,
        firstParentOnly: true,
      )).map((commit) => commit.id),
      [mergeId, leftId, rootId],
    );
    expect(
      (await repository.walkHistory(
        start: mergeId,
        limit: 2,
      )).map((commit) => commit.id),
      [mergeId, leftId],
    );
    await expectLater(
      repository.walkHistory(start: blobId),
      throwsA(isA<GitObjectFormatException>()),
    );
  });

  test(
    'native commit creation interoperates and compare-and-swaps refs',
    () async {
      final repository = await GitRepository.init(
        temporaryDirectory,
        backend: GitBackendType.native,
      );
      final treeId = await repository.writeObject(GitTree(entries: []));
      final signature = GitSignature(
        name: 'Dart Git',
        email: 'dart@example.test',
        timestamp: DateTime.utc(2024),
        timezone: '+0000',
      );
      final firstCommit = GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'native initial\n',
      );
      final firstId = await repository.createCommit(
        firstCommit,
        updateRef: 'refs/heads/main',
      );
      final secondCommit = GitCommit(
        treeId: treeId,
        author: signature,
        committer: signature,
        message: 'native second\n',
        parentIds: [firstId],
      );
      final secondId = await repository.createCommit(
        secondCommit,
        updateRef: 'refs/heads/main',
        expectedOld: firstId,
      );
      final result = await Process.run('git', [
        '-C',
        temporaryDirectory.path,
        'rev-parse',
        'refs/heads/main',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(GitObjectId.parse((result.stdout as String).trim()), secondId);
      expect(
        (await repository.walkHistory(start: secondId))
            .map((commit) => commit.id),
        [secondId, firstId],
      );
      expect((await repository.readCommitTree(secondId)).id, treeId);
    },
    skip: nativeGitSkip,
  );

  test('lists, creates, and deletes branches and tags', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final commitId = await _writeCommit(repository);
    final blobId = await repository.writeObject(GitBlob.text('tag target'));
    await repository.createRef('refs/heads/main', commitId);

    expect(await repository.createBranch('topic/feature'), commitId);
    expect(
      await repository.listBranches(),
      containsAll([
        GitNamedRef(name: 'main', id: commitId),
        GitNamedRef(name: 'topic/feature', id: commitId),
      ]),
    );
    await expectLater(
      repository.deleteBranch('main'),
      throwsA(isA<GitReferenceConflictException>()),
    );
    expect(await repository.deleteBranch('topic/feature'), isTrue);
    expect(await repository.deleteBranch('topic/feature'), isFalse);
    await expectLater(
      repository.createBranch('bad..name', target: commitId),
      throwsA(isA<GitReferenceFormatException>()),
    );
    await expectLater(
      repository.createBranch('not-a-commit', target: blobId),
      throwsArgumentError,
    );

    expect(await repository.createTag('lightweight/v1', blobId), blobId);
    final tagger = GitSignature(
      name: 'Dart Git',
      email: 'dart@example.test',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    final annotatedTagId = await repository.createTag(
      'release/v1',
      commitId,
      tagger: tagger,
      message: 'release one\n',
    );
    expect(annotatedTagId, isNot(commitId));
    expect(await repository.requireTypedObject(annotatedTagId), isA<GitTag>());
    expect(
      await repository.listTags(),
      containsAll([
        GitNamedRef(name: 'lightweight/v1', id: blobId),
        GitNamedRef(name: 'release/v1', id: annotatedTagId),
      ]),
    );
    await expectLater(
      repository.createTag('release/v1', commitId),
      throwsA(isA<GitReferenceConflictException>()),
    );
    await expectLater(
      repository.createTag('partial', commitId, tagger: tagger),
      throwsArgumentError,
    );
    expect(await repository.deleteTag('release/v1'), isTrue);
    expect(await repository.deleteTag('release/v1'), isFalse);
  });

  test('native branch and tag APIs see packed refs', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
    );
    final commitId = await _writeCommit(repository);
    await repository.createRef('refs/heads/main', commitId);
    await repository.setHeadSymbolic('refs/heads/main');
    await repository.createBranch('topic/native');
    await repository.createTag('native/v1', commitId);
    final packResult = await Process.run('git', [
      '-C',
      temporaryDirectory.path,
      'pack-refs',
      '--all',
    ]);
    expect(packResult.exitCode, 0, reason: '${packResult.stderr}');

    expect(
      await repository.listBranches(),
      containsAll([
        GitNamedRef(name: 'main', id: commitId),
        GitNamedRef(name: 'topic/native', id: commitId),
      ]),
    );
    expect(
      await repository.listTags(),
      contains(GitNamedRef(name: 'native/v1', id: commitId)),
    );
    expect(await repository.deleteBranch('topic/native'), isTrue);
    expect(await repository.deleteTag('native/v1'), isTrue);
  }, skip: nativeGitSkip);

  test('concurrent ref creation permits only one writer', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final id = await repository.writeObject(GitBlob.text('target'));

    Future<bool> tryCreate() async {
      try {
        await repository.createRef('refs/heads/race', id);
        return true;
      } on GitReferenceConflictException {
        return false;
      }
    }

    final results = await Future.wait([tryCreate(), tryCreate()]);
    expect(results.where((created) => created), hasLength(1));
    expect(await repository.readRef('refs/heads/race'), id);
  });

  test('resolves symbolic refs, unborn HEAD, and detached HEAD', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final unbornHead = await repository.readHead();
    expect(unbornHead.target, 'refs/heads/main');
    expect(unbornHead.objectId, isNull);
    expect(unbornHead.isUnborn, isTrue);

    final id = await repository.writeObject(GitBlob.text('head target'));
    await repository.createRef('refs/heads/main', id);
    await repository.setSymbolicRef('refs/heads/alias', 'refs/heads/main');
    expect(
      await repository.readSymbolicRef('refs/heads/alias'),
      'refs/heads/main',
    );
    expect(await repository.resolveRef('refs/heads/alias'), id);
    await repository.setHeadSymbolic('refs/heads/alias');
    expect((await repository.readHead()).objectId, id);

    await repository.setSymbolicRef('refs/heads/cycle-a', 'refs/heads/cycle-b');
    await repository.setSymbolicRef('refs/heads/cycle-b', 'refs/heads/cycle-a');
    await expectLater(
      repository.resolveRef('refs/heads/cycle-a'),
      throwsA(isA<GitReferenceFormatException>()),
    );

    await repository.setHeadDetached(id);
    final detachedHead = await repository.readHead();
    expect(detachedHead.isDetached, isTrue);
    expect(detachedHead.target, isNull);
    expect(detachedHead.objectId, id);
    expect(await repository.resolveRef('HEAD'), id);
  });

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

      final bareDirectory = Directory(
        '${temporaryDirectory.path}/native_bare_repo',
      );
      final bareInit = await Process.run('git', [
        'init',
        '--bare',
        '--quiet',
        bareDirectory.path,
      ]);
      expect(bareInit.exitCode, 0, reason: '${bareInit.stderr}');
      final bareBlobFile = File('${temporaryDirectory.path}/bare_blob.txt');
      await bareBlobFile.writeAsString('created in a bare repository');
      final bareObject = await Process.run('git', [
        '--git-dir',
        bareDirectory.path,
        'hash-object',
        '-w',
        bareBlobFile.path,
      ]);
      expect(bareObject.exitCode, 0, reason: '${bareObject.stderr}');
      final bareObjectId = GitObjectId.parse(
        (bareObject.stdout as String).trim(),
      );
      final openedBareRepository = await GitRepository.open(bareDirectory);
      final bareBlob = await openedBareRepository.requireTypedObject(
        bareObjectId,
      );
      expect((bareBlob as GitBlob).text, 'created in a bare repository');
    },
    skip: nativeGitSkip,
  );
}

Future<GitObjectId> _writeCommit(GitRepository repository) async {
  final treeId = await repository.writeObject(GitTree(entries: []));
  final signature = GitSignature(
    name: 'Dart Git',
    email: 'dart@example.test',
    timestamp: DateTime.utc(2024),
    timezone: '+0000',
  );
  return await repository.writeObject(
    GitCommit(
      treeId: treeId,
      author: signature,
      committer: signature,
      message: 'test commit\n',
    ),
  );
}

Future<bool> _tryChmod(List<String> arguments) async {
  try {
    return (await Process.run('chmod', arguments)).exitCode == 0;
  } on ProcessException {
    return false;
  }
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

String? _sha256GitSkipReason() {
  final nativeSkip = _nativeGitSkipReason();
  if (nativeSkip != null) return nativeSkip;

  final probeDirectory = Directory.systemTemp.createTempSync(
    'dart_git_sha256_probe_',
  );
  try {
    final result = Process.runSync('git', [
      'init',
      '--quiet',
      '--object-format=sha256',
      probeDirectory.path,
    ]);
    if (result.exitCode == 0) return null;
    final error = (result.stderr as String).trim();
    final reason = error.isEmpty
        ? 'Git does not support SHA-256 repositories.'
        : error;
    return 'Native Git SHA-256 tests skipped: $reason';
  } on ProcessException catch (error) {
    return 'Native Git SHA-256 tests skipped: ${error.message}';
  } finally {
    if (probeDirectory.existsSync()) {
      probeDirectory.deleteSync(recursive: true);
    }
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
