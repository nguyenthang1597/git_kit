import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:git_kit/git_kit.dart';
import 'package:test/test.dart';

void main() {
  final nativeGitSkip = _nativeGitSkipReason();
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'git_kit_workflow_test_',
    );
  });

  tearDown(() async {
    for (var attempt = 0; attempt < 10; attempt++) {
      if (!temporaryDirectory.existsSync()) break;
      try {
        await temporaryDirectory.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  final signature = GitSignature(
    name: 'Integration Test',
    email: 'integration@example.test',
    timestamp: DateTime.utc(2026, 2, 1, 12),
    timezone: '+0000',
  );

  Future<void> runCommonWorkflow(
    Directory repoDir,
    GitBackendType backend,
  ) async {
    // 1. Initialize repository and verify unborn HEAD.
    final repository = await GitRepository.init(repoDir, backend: backend);
    final unbornHead = await repository.readHead();
    expect(unbornHead.isDetached, isFalse);
    expect(unbornHead.isUnborn, isTrue);

    // 2. Write files and verify untracked status.
    final readme = File('${repoDir.path}/README.md');
    final libDir = Directory('${repoDir.path}/lib');
    await libDir.create(recursive: true);
    final appFile = File('${libDir.path}/app.dart');
    await readme.writeAsString('# App\n');
    await appFile.writeAsString("String version() => '1.0.0';\n");

    final beforeStage = await repository.status();
    expect(beforeStage.isClean, isFalse);
    expect(beforeStage.entries.map((entry) => (entry.path, entry.unstaged)), [
      ('README.md', GitStatusChange.untracked),
      ('lib/app.dart', GitStatusChange.untracked),
    ]);

    // 3. Stage files, unstage one, re-stage, and commit on main.
    await repository.stage('README.md');
    await repository.stage('lib');
    await repository.unstage('README.md');
    final afterUnstage = await repository.status();
    expect(afterUnstage.entries.map((e) => (e.path, e.staged, e.unstaged)), [
      ('README.md', null, GitStatusChange.untracked),
      ('lib/app.dart', GitStatusChange.added, null),
    ]);

    await repository.stage('README.md');
    final tree1 = await repository.writeIndexTree();
    final initialBranch = (await repository.readHead()).target!;
    final commit1 = await repository.createCommit(
      GitCommit(
        treeId: tree1,
        author: signature,
        committer: signature,
        message: 'Initial commit\n',
      ),
      updateRef: initialBranch,
    );
    expect((await repository.status()).isClean, isTrue);

    // 4. Create branch, check it out, modify/stage/commit with CAS.
    await repository.createBranch('feature', target: commit1);
    await repository.checkoutBranch('feature');
    expect((await repository.readHead()).target, 'refs/heads/feature');

    await appFile.writeAsString("String version() => '1.1.0';\n");
    final worktreeDiff = await repository.diffWorktree();
    expect(worktreeDiff.entries.map((entry) => entry.path), ['lib/app.dart']);

    await repository.stage('lib/app.dart');
    final indexDiff = await repository.diffIndex();
    expect(indexDiff.entries.map((entry) => entry.path), ['lib/app.dart']);

    final tree2 = await repository.writeIndexTree();
    final commit2 = await repository.createCommit(
      GitCommit(
        treeId: tree2,
        parentIds: [commit1],
        author: signature,
        committer: signature,
        message: 'Bump version to 1.1.0\n',
      ),
      updateRef: 'refs/heads/feature',
      expectedOld: commit1,
    );
    expect((await repository.status()).isClean, isTrue);

    // 5. Inspect tags, diffs, tree path navigation, and history.
    await repository.createTag(
      'v1.1.0',
      commit2,
      tagger: signature,
      message: 'Release 1.1.0\n',
    );
    expect((await repository.listTags()).map((t) => t.name), ['v1.1.0']);

    final commitDiff = await repository.diffCommits(commit1, commit2);
    expect(commitDiff.entries, hasLength(1));
    expect(commitDiff.entries.single.path, 'lib/app.dart');

    final blob = await repository.readCommitPath(commit2, 'lib/app.dart');
    expect(blob, isA<GitBlob>());
    expect((blob! as GitBlob).text, "String version() => '1.1.0';\n");

    final history = await repository.walkHistory();
    expect(history.map((commit) => commit.message), [
      'Bump version to 1.1.0\n',
      'Initial commit\n',
    ]);

    // 6. Checkout detached commit, switch back to initial branch, and reset.
    await repository.checkout(commit1);
    final detached = await repository.readHead();
    expect(detached.isDetached, isTrue);
    expect(detached.objectId, commit1);
    expect(await appFile.readAsString(), "String version() => '1.0.0';\n");

    final mainBranchName = initialBranch.substring('refs/heads/'.length);
    await repository.checkoutBranch(mainBranchName);
    await repository.checkoutBranch('feature');
    await repository.reset(commit1);
    expect(await repository.resolveRef('refs/heads/feature'), commit1);
    expect(await appFile.readAsString(), "String version() => '1.0.0';\n");

    // 7. Re-open from a nested subdirectory and clean up branch/tag.
    final reopened = await GitRepository.open(libDir, backend: backend);
    expect(
      reopened.directory.resolveSymbolicLinksSync(),
      repoDir.resolveSymbolicLinksSync(),
    );
    await reopened.checkoutBranch(mainBranchName);
    expect(await reopened.deleteBranch('feature'), isTrue);
    expect(await reopened.deleteTag('v1.1.0'), isTrue);
    expect(await reopened.listBranches(), hasLength(1));
    expect(await reopened.listTags(), isEmpty);
  }

  test(
    'runs end-to-end workflow (init, stage, commit, branch, checkout, status, '
    'history) with the pure-Dart backend',
    () async {
      await runCommonWorkflow(temporaryDirectory, GitBackendType.dart);
    },
  );

  test(
    'runs identical end-to-end workflow with the native Git backend',
    () async {
      await runCommonWorkflow(temporaryDirectory, GitBackendType.native);
    },
    skip: nativeGitSkip,
  );

  test(
    'writeIndexTree rejects unresolved merge conflicts in the index',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      final blobId = await repository.writeObject(GitBlob.text('conflict\n'));
      await repository.writeIndex(
        GitIndex(
          entries: [
            GitIndexEntry(
              path: 'conflict.txt',
              mode: GitFileMode.regularFile,
              objectId: blobId,
              stage: 1,
            ),
            GitIndexEntry(
              path: 'conflict.txt',
              mode: GitFileMode.regularFile,
              objectId: blobId,
              stage: 2,
            ),
          ],
        ),
      );
      await expectLater(
        repository.writeIndexTree(),
        throwsA(isA<GitWorktreeConflictException>()),
      );
    },
  );

  test('pure-Dart blob streaming cleans up on early cancellation, mid-stream '
      'errors, and concurrent writes', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final payload = List<int>.filled(128 * 1024, 0x41);
    final blobId = await repository.writeObject(GitBlob(payload));

    // Early cancellation of readBlobStream.
    final firstChunk = await repository.readBlobStream(blobId).first;
    expect(firstChunk, isNotEmpty);

    // Error mid-stream during writeBlobStream must remove temp files.
    final failingStream = Stream<List<int>>.multi((controller) {
      controller
        ..add(utf8.encode('partial'))
        ..addError(StateError('stream aborted'));
      unawaited(controller.close());
    });
    await expectLater(
      repository.writeBlobStream(failingStream, size: 100),
      throwsA(isA<StateError>()),
    );
    final objectsDir = Directory('${temporaryDirectory.path}/.git/objects');
    final leftoverTemps = objectsDir
        .listSync()
        .where((entity) => entity.path.contains('tmp_obj_'))
        .toList();
    expect(leftoverTemps, isEmpty);

    // Concurrent writeBlobStream calls must not collide on temp filenames.
    final ids = await Future.wait([
      for (var i = 0; i < 8; i++)
        repository.writeBlobStream(
          Stream.value(utf8.encode('concurrent blob payload $i\n')),
          size: utf8.encode('concurrent blob payload $i\n').length,
        ),
    ]);
    expect(ids.toSet(), hasLength(8));
    for (var i = 0; i < 8; i++) {
      final stored = await repository.requireBlob(ids[i]);
      expect(stored.text, 'concurrent blob payload $i\n');
    }
  });

  test('native backend cleans up subprocesses on early stream cancellation, '
      'mid-stream errors, and command timeouts', () async {
    final repository = await GitRepository.init(
      temporaryDirectory,
      backend: GitBackendType.native,
      commandTimeout: const Duration(seconds: 10),
    );
    final payload = List<int>.filled(256 * 1024, 0x42);
    final blobId = await repository.writeObject(GitBlob(payload));

    // Early cancellation of native readBlobStream terminates cat-file cleanly.
    final firstChunk = await repository.readBlobStream(blobId).first;
    expect(firstChunk, isNotEmpty);

    // Mid-stream failure terminates native hash-object cleanly.
    final failingStream = Stream<List<int>>.multi((controller) {
      controller
        ..add(utf8.encode('chunk'))
        ..addError(StateError('native stream aborted'));
      unawaited(controller.close());
    });
    await expectLater(
      repository.writeBlobStream(failingStream, size: 64),
      throwsA(isA<StateError>()),
    );

    // Subprocess timeout kills stalled native git fetch and sets timedOut.
    final stalledServer = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final pendingRequests = <HttpRequest>[];
    final subscription = stalledServer.listen(pendingRequests.add);
    try {
      final timedRepo = await GitRepository.open(
        temporaryDirectory,
        backend: GitBackendType.native,
        commandTimeout: const Duration(milliseconds: 250),
      );
      await timedRepo.addRemote(
        'stalled',
        'http://127.0.0.1:${stalledServer.port}/repo.git',
      );
      await expectLater(
        timedRepo.fetch(remote: 'stalled'),
        throwsA(
          isA<GitProcessException>().having(
            (error) => error.timedOut,
            'timedOut',
            isTrue,
          ),
        ),
      );
    } finally {
      await subscription.cancel();
      await stalledServer.close(force: true);
    }

    // Invalid timeout values are rejected.
    expect(
      () => NativeGitBackend(
        directory: temporaryDirectory,
        commandTimeout: Duration.zero,
      ),
      throwsArgumentError,
    );
  }, skip: nativeGitSkip);

  test(
    'reports platform-appropriate file mode behavior on the current OS',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      final script = File('${temporaryDirectory.path}/run.sh');
      await script.writeAsString('#!/bin/sh\necho ok\n');
      if (!Platform.isWindows) {
        final chmod = await Process.run('chmod', ['755', '--', script.path]);
        expect(chmod.exitCode, 0);
      }
      await repository.stage('run.sh');
      final index = await repository.readIndex();
      final entry = index.entries.single;
      if (Platform.isWindows) {
        expect(entry.mode, GitFileMode.regularFile);
      } else {
        expect(entry.mode, GitFileMode.executableFile);
      }
    },
  );
}

String? _nativeGitSkipReason() {
  try {
    final result = Process.runSync('git', ['--version']);
    if (result.exitCode == 0) return null;
    return 'Native Git executable returned exit code ${result.exitCode}.';
  } on ProcessException catch (error) {
    return 'Native Git executable is unavailable: ${error.message}';
  }
}
