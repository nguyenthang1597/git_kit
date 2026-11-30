import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:git_kit/git_kit.dart';
import 'package:test/test.dart';

void main() {
  final nativeGitSkip = _nativeGitSkipReason();
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'git_kit_ergonomics_test_',
    );
  });

  tearDown(() async {
    if (temporaryDirectory.existsSync()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  group('initialBranch', () {
    for (final backendType in GitBackendType.values) {
      test(
        'sets custom initial branch on ${backendType.name} backend',
        () async {
          final repoDir = Directory(
            '${temporaryDirectory.path}/repo_${backendType.name}',
          );
          final repository = await GitRepository.init(
            repoDir,
            backend: backendType,
            initialBranch: 'develop',
          );
          final head = await repository.readHead();
          expect(head.target, 'refs/heads/develop');
          expect(head.objectId, isNull);
          expect(head.isUnborn, isTrue);

          final nestedDir = Directory(
            '${temporaryDirectory.path}/nested_${backendType.name}',
          );
          final nestedRepo = await GitRepository.init(
            nestedDir,
            backend: backendType,
            initialBranch: 'release/v1',
          );
          expect((await nestedRepo.readHead()).target, 'refs/heads/release/v1');
        },
        skip: backendType == GitBackendType.native ? nativeGitSkip : null,
      );

      test(
        'rejects invalid initial branch names on ${backendType.name} backend',
        () async {
          for (final badName in const ['-bad', 'HEAD', 'a..b', 'bad name']) {
            final dir = Directory(
              '${temporaryDirectory.path}/bad_${backendType.name}_'
              '${badName.hashCode}',
            );
            await expectLater(
              GitRepository.init(
                dir,
                backend: backendType,
                initialBranch: badName,
              ),
              throwsA(isA<GitReferenceFormatException>()),
            );
            expect(dir.existsSync(), isFalse);
          }
        },
        skip: backendType == GitBackendType.native ? nativeGitSkip : null,
      );
    }
  });

  group('history & ancestry helpers', () {
    for (final backendType in GitBackendType.values) {
      test('isAncestor, commitCount, and commitsAheadBehind on '
          '${backendType.name} backend', () async {
        final repoDir = Directory(
          '${temporaryDirectory.path}/history_${backendType.name}',
        );
        final repo = await GitRepository.init(
          repoDir,
          backend: backendType,
          initialBranch: 'main',
        );

        // Unborn HEAD returns 0 commits.
        expect(await repo.commitCount(), 0);

        // Build a commit graph:
        //       c1 (root)
        //      /  \
        //    c2    f1
        //    |     |
        //    c3    f2
        //      \  /
        //       m1 (parents: [c3, f2])
        //       |
        //       c4
        final c1 = await _makeCommit(repo, 'c1', parents: const []);
        final c2 = await _makeCommit(repo, 'c2', parents: [c1]);
        final c3 = await _makeCommit(repo, 'c3', parents: [c2]);
        final f1 = await _makeCommit(repo, 'f1', parents: [c1]);
        final f2 = await _makeCommit(repo, 'f2', parents: [f1]);
        final m1 = await _makeCommit(repo, 'm1', parents: [c3, f2]);
        final c4 = await _makeCommit(repo, 'c4', parents: [m1]);
        final orphan = await _makeCommit(repo, 'orphan', parents: const []);

        await repo.createRef('refs/heads/main', c4);

        // isAncestor
        expect(await repo.isAncestor(c1, c1), isTrue);
        expect(await repo.isAncestor(c1, c4), isTrue);
        expect(await repo.isAncestor(f1, c4), isTrue);
        expect(await repo.isAncestor(c3, m1), isTrue);
        expect(await repo.isAncestor(c4, c1), isFalse);
        expect(await repo.isAncestor(c2, f2), isFalse);
        expect(await repo.isAncestor(f2, c3), isFalse);
        expect(await repo.isAncestor(orphan, c4), isFalse);

        // Non-commit and missing IDs throw.
        final blobId = await repo.writeObject(GitBlob(utf8.encode('hi')));
        await expectLater(
          repo.isAncestor(blobId, c4),
          throwsA(isA<GitObjectFormatException>()),
        );
        final missingId = GitObjectId.parse(
          '1111111111111111111111111111111111111111',
        );
        await expectLater(
          repo.isAncestor(c1, missingId),
          throwsA(isA<GitObjectNotFoundException>()),
        );

        // commitCount
        expect(await repo.commitCount(), 7);
        expect(await repo.commitCount(firstParentOnly: true), 5);
        expect(await repo.commitCount(from: f2), 3);
        expect(await repo.commitCount(from: c1), 1);

        // commitsAheadBehind
        final same = await repo.commitsAheadBehind(c3, c3);
        expect(same, const GitAheadBehind(ahead: 0, behind: 0));
        expect(same.isUpToDate, isTrue);

        final fastForward = await repo.commitsAheadBehind(c3, c1);
        expect(fastForward, const GitAheadBehind(ahead: 2, behind: 0));
        expect(fastForward.isUpToDate, isFalse);

        final behindOnly = await repo.commitsAheadBehind(c1, f2);
        expect(behindOnly, const GitAheadBehind(ahead: 0, behind: 2));

        final diverged = await repo.commitsAheadBehind(c3, f2);
        expect(diverged, const GitAheadBehind(ahead: 2, behind: 2));

        final afterMerge = await repo.commitsAheadBehind(c4, f2);
        expect(afterMerge, const GitAheadBehind(ahead: 4, behind: 0));

        final unrelated = await repo.commitsAheadBehind(c2, orphan);
        expect(unrelated, const GitAheadBehind(ahead: 2, behind: 1));

        // Cross-check with native `git rev-list --left-right --count` when
        // native git is available.
        if (nativeGitSkip == null) {
          for (final pair in [
            (c3, f2),
            (c4, f2),
            (c1, c4),
            (c2, orphan),
            (m1, c3),
          ]) {
            final result = await Process.run('git', [
              'rev-list',
              '--left-right',
              '--count',
              '${pair.$1.hex}...${pair.$2.hex}',
            ], workingDirectory: repoDir.path);
            expect(result.exitCode, 0);
            final parts = (result.stdout as String).trim().split('\t');
            final expected = GitAheadBehind(
              ahead: int.parse(parts[0]),
              behind: int.parse(parts[1]),
            );
            expect(await repo.commitsAheadBehind(pair.$1, pair.$2), expected);
          }
        }
      }, skip: backendType == GitBackendType.native ? nativeGitSkip : null);
    }
  });

  group('upstream tracking & remote default branch', () {
    for (final backendType in GitBackendType.values) {
      test('configures and inspects branch tracking and remote default branch '
          'on ${backendType.name} backend', () async {
        final repoDir = Directory(
          '${temporaryDirectory.path}/tracking_${backendType.name}',
        );
        final repo = await GitRepository.init(
          repoDir,
          backend: backendType,
          initialBranch: 'main',
        );
        final c1 = await _makeCommit(repo, 'c1', parents: const []);
        final c2 = await _makeCommit(repo, 'c2', parents: [c1]);
        final c3 = await _makeCommit(repo, 'c3', parents: [c1]);
        await repo.createRef('refs/heads/main', c2);

        expect(await repo.branchTracking('main'), isNull);
        expect(await repo.remoteDefaultBranch('origin'), isNull);

        // Missing branch or remote throws typed errors.
        await expectLater(
          repo.setBranchUpstream('missing', remote: 'origin'),
          throwsA(isA<GitReferenceNotFoundException>()),
        );
        await expectLater(
          repo.setBranchUpstream('main', remote: 'origin'),
          throwsA(isA<GitRemoteNotFoundException>()),
        );

        await repo.addRemote('origin', 'https://example.test/repo.git');
        await repo.setBranchUpstream('main', remote: 'origin');

        // Before remote tracking ref exists locally:
        final beforeFetch = await repo.branchTracking('main');
        expect(
          beforeFetch,
          GitBranchTracking(
            branch: 'main',
            remote: 'origin',
            mergeRef: 'refs/heads/main',
            trackingRef: 'refs/remotes/origin/main',
            localCommitId: c2,
          ),
        );

        // Populate remote-tracking ref and verify divergence.
        await repo.createRef('refs/remotes/origin/main', c3);
        final diverged = await repo.branchTracking('main');
        expect(
          diverged,
          GitBranchTracking(
            branch: 'main',
            remote: 'origin',
            mergeRef: 'refs/heads/main',
            trackingRef: 'refs/remotes/origin/main',
            localCommitId: c2,
            upstreamCommitId: c3,
            aheadBehind: const GitAheadBehind(ahead: 1, behind: 1),
          ),
        );

        // Custom fetch refspec mapping.
        await repo.addRemote(
          'upstream',
          'https://example.test/upstream.git',
          fetchRefspecs: const [
            '+refs/heads/release/*:refs/remotes/upstream/rel/*',
          ],
        );
        await repo.createBranch('topic', target: c2);
        await repo.setBranchUpstream(
          'topic',
          remote: 'upstream',
          mergeRef: 'refs/heads/release/v2',
        );
        await repo.createRef('refs/remotes/upstream/rel/v2', c1);
        final customTracking = await repo.branchTracking('topic');
        expect(customTracking?.trackingRef, 'refs/remotes/upstream/rel/v2');
        expect(
          customTracking?.aheadBehind,
          const GitAheadBehind(ahead: 1, behind: 0),
        );

        // Local repository upstream (remote: '.').
        await repo.createBranch('local-child', target: c2);
        await repo.setBranchUpstream(
          'local-child',
          remote: '.',
          mergeRef: 'refs/heads/main',
        );
        final localTracking = await repo.branchTracking('local-child');
        expect(localTracking?.remote, '.');
        expect(localTracking?.trackingRef, 'refs/heads/main');
        expect(
          localTracking?.aheadBehind,
          const GitAheadBehind(ahead: 0, behind: 0),
        );

        // Symbolic refs/remotes/<remote>/HEAD -> remoteDefaultBranch.
        await repo.setSymbolicRef(
          'refs/remotes/origin/HEAD',
          'refs/remotes/origin/main',
        );
        expect(await repo.remoteDefaultBranch('origin'), 'main');

        await repo.setSymbolicRef(
          'refs/remotes/upstream/HEAD',
          'refs/remotes/upstream/release/v2',
        );
        expect(await repo.remoteDefaultBranch('upstream'), 'release/v2');
      }, skip: backendType == GitBackendType.native ? nativeGitSkip : null);
    }

    test(
      'reads remoteDefaultBranch and branchTracking from a native git clone',
      () async {
        final upstreamDir = Directory('${temporaryDirectory.path}/upstream');
        final upstream = await GitRepository.init(
          upstreamDir,
          backend: GitBackendType.native,
          initialBranch: 'trunk',
        );
        final c1 = await _makeCommit(upstream, 'c1', parents: const []);
        await upstream.createRef('refs/heads/trunk', c1);

        final cloneDir = Directory('${temporaryDirectory.path}/cloned');
        final cloneResult = await Process.run('git', [
          'clone',
          '--quiet',
          upstreamDir.path,
          cloneDir.path,
        ]);
        expect(cloneResult.exitCode, 0);

        final nativeClone = await GitRepository.open(
          cloneDir,
          backend: GitBackendType.native,
        );
        expect(await nativeClone.remoteDefaultBranch('origin'), 'trunk');
        final tracking = await nativeClone.branchTracking('trunk');
        expect(tracking?.remote, 'origin');
        expect(tracking?.mergeRef, 'refs/heads/trunk');
        expect(tracking?.trackingRef, 'refs/remotes/origin/trunk');
        expect(
          tracking?.aheadBehind,
          const GitAheadBehind(ahead: 0, behind: 0),
        );
      },
      skip: nativeGitSkip,
    );
  });

  group('worktrees', () {
    test(
      'pure-Dart backend inspects single worktree and rejects add/remove',
      () async {
        final repoDir = Directory('${temporaryDirectory.path}/dart_wt');
        final repo = await GitRepository.init(repoDir);
        final c1 = await _makeCommit(repo, 'c1', parents: const []);
        await repo.createRef('refs/heads/main', c1);

        expect(await repo.isSecondaryWorktree(), isFalse);
        final worktrees = await repo.listWorktrees();
        expect(worktrees, hasLength(1));
        expect(worktrees.single.isMain, isTrue);
        expect(worktrees.single.isBare, isFalse);
        expect(worktrees.single.isLocked, isFalse);
        expect(worktrees.single.isPrunable, isFalse);
        expect(
          worktrees.single.head,
          GitHead(target: 'refs/heads/main', objectId: c1),
        );

        final linkedPath = Directory('${temporaryDirectory.path}/linked');
        await expectLater(
          repo.addWorktree(linkedPath),
          throwsA(isA<GitOperationNotSupportedException>()),
        );
        await expectLater(
          repo.removeWorktree(linkedPath),
          throwsA(isA<GitOperationNotSupportedException>()),
        );
      },
    );

    test(
      'native backend manages worktrees and both backends inspect them',
      () async {
        final mainDir = Directory('${temporaryDirectory.path}/main_repo');
        final repo = await GitRepository.init(
          mainDir,
          backend: GitBackendType.native,
          initialBranch: 'main',
        );
        await repo.setConfig('core.autocrlf', 'false');

        await File('${mainDir.path}/readme.txt').writeAsString('hello\n');
        await repo.stage('readme.txt');
        final treeId = await repo.writeIndexTree();
        final c1 = await repo.createCommit(
          GitCommit(
            treeId: treeId,
            author: _signature(),
            committer: _signature(),
            message: 'Initial commit\n',
          ),
          updateRef: 'refs/heads/main',
        );
        await repo.createBranch('existing', target: c1);

        // Argument validation on addWorktree.
        await expectLater(
          repo.addWorktree(
            Directory('${temporaryDirectory.path}/invalid_1'),
            createBranch: true,
          ),
          throwsArgumentError,
        );
        await expectLater(
          repo.addWorktree(
            Directory('${temporaryDirectory.path}/invalid_2'),
            branch: 'existing',
            commitId: c1,
          ),
          throwsArgumentError,
        );
        await expectLater(
          repo.addWorktree(
            Directory('${temporaryDirectory.path}/invalid_3'),
            branch: '-bad',
            createBranch: true,
          ),
          throwsA(isA<GitReferenceFormatException>()),
        );

        // 1. Add linked worktree with new branch.
        final wtNewBranchDir = Directory(
          '${temporaryDirectory.path}/wt_feature',
        );
        final wtFeature = await repo.addWorktree(
          wtNewBranchDir,
          branch: 'feature',
          commitId: c1,
          createBranch: true,
        );
        expect(wtFeature.isMain, isFalse);
        expect(wtFeature.isBare, isFalse);
        expect(wtFeature.isLocked, isFalse);
        expect(wtFeature.isPrunable, isFalse);
        expect(
          wtFeature.head,
          GitHead(target: 'refs/heads/feature', objectId: c1),
        );

        // 2. Add linked worktree checking out existing branch.
        final wtExistingDir = Directory(
          '${temporaryDirectory.path}/wt_existing',
        );
        final wtExisting = await repo.addWorktree(
          wtExistingDir,
          branch: 'existing',
        );
        expect(
          wtExisting.head,
          GitHead(target: 'refs/heads/existing', objectId: c1),
        );

        // 3. Add detached linked worktree.
        final wtDetachedDir = Directory(
          '${temporaryDirectory.path}/wt_detached',
        );
        final wtDetached = await repo.addWorktree(wtDetachedDir, commitId: c1);
        expect(wtDetached.head, GitHead(target: null, objectId: c1));
        expect(wtDetached.head!.isDetached, isTrue);

        // Inspect from main with both backends.
        final dartMain = await GitRepository.open(mainDir);
        expect(await dartMain.isSecondaryWorktree(), isFalse);
        final dartWorktrees = await dartMain.listWorktrees();
        final nativeWorktrees = await repo.listWorktrees();
        expect(dartWorktrees, hasLength(4));
        expect(nativeWorktrees, dartWorktrees);

        // Inspect from linked worktree with both backends.
        for (final backendType in GitBackendType.values) {
          final linkedRepo = await GitRepository.open(
            wtNewBranchDir,
            backend: backendType,
          );
          expect(await linkedRepo.isSecondaryWorktree(), isTrue);
          expect(await linkedRepo.listWorktrees(), dartWorktrees);
          expect((await linkedRepo.status()).isClean, isTrue);
        }

        // Lock detection.
        final lockFile = File('${wtDetached.gitDirectory.path}/locked');
        await lockFile.writeAsString('maintenance\n');
        final lockedEntry = (await dartMain.listWorktrees()).firstWhere(
          (w) => w.gitDirectory.path == wtDetached.gitDirectory.path,
        );
        expect(lockedEntry.isLocked, isTrue);
        await lockFile.delete();

        // Prunable detection when a linked worktree folder disappears.
        await wtDetachedDir.delete(recursive: true);
        final prunableEntry = (await dartMain.listWorktrees()).firstWhere(
          (w) => w.gitDirectory.path == wtDetached.gitDirectory.path,
        );
        expect(prunableEntry.isPrunable, isTrue);

        // Remove clean worktree.
        await repo.removeWorktree(wtExistingDir);
        expect(wtExistingDir.existsSync(), isFalse);

        // Dirty worktree requires force: true.
        await File('${wtNewBranchDir.path}/readme.txt')
            .writeAsString('dirty\n');
        await expectLater(
          repo.removeWorktree(wtNewBranchDir),
          throwsA(isA<GitProcessException>()),
        );
        await repo.removeWorktree(wtNewBranchDir, force: true);
        expect(wtNewBranchDir.existsSync(), isFalse);
      },
      skip: nativeGitSkip,
    );

    test(
      'inspects bare repository and linked worktree on both backends',
      () async {
        final bareDir = Directory('${temporaryDirectory.path}/bare.git');
        await bareDir.create(recursive: true);
        final initResult = await Process.run('git', [
          'init',
          '--bare',
          '--quiet',
          '--initial-branch=main',
        ], workingDirectory: bareDir.path);
        expect(initResult.exitCode, 0);

        final bareRepo = await GitRepository.open(
          bareDir,
          backend: GitBackendType.native,
        );
        final c1 = await _makeCommit(bareRepo, 'bare_c1', parents: const []);
        await bareRepo.createRef('refs/heads/main', c1);

        final linkedDir = Directory('${temporaryDirectory.path}/bare_linked');
        final added = await bareRepo.addWorktree(linkedDir, branch: 'main');
        expect(added.isMain, isFalse);
        expect(added.isBare, isFalse);

        for (final backendType in GitBackendType.values) {
          final openedBare = await GitRepository.open(
            bareDir,
            backend: backendType,
          );
          expect(await openedBare.isSecondaryWorktree(), isFalse);
          final bareWorktrees = await openedBare.listWorktrees();
          expect(bareWorktrees, hasLength(2));
          expect(bareWorktrees.first.isMain, isTrue);
          expect(bareWorktrees.first.isBare, isTrue);
          expect(bareWorktrees.last.isMain, isFalse);
          expect(
            bareWorktrees.last.head,
            GitHead(target: 'refs/heads/main', objectId: c1),
          );

          final openedLinked = await GitRepository.open(
            linkedDir,
            backend: backendType,
          );
          expect(await openedLinked.isSecondaryWorktree(), isTrue);
          expect(await openedLinked.listWorktrees(), bareWorktrees);
        }
      },
      skip: nativeGitSkip,
    );
  });

  group('NativeGitBackend.runGit escape hatch', () {
    test(
      'executes arbitrary git commands with text, binary, and error handling',
      () async {
        final repoDir = Directory('${temporaryDirectory.path}/raw_git');
        final backend = NativeGitBackend(directory: repoDir);
        await backend.initialize(initialBranch: 'main');
        final repo = GitRepository.withBackend(
          backend: backend,
          directory: repoDir,
        );

        final textResult = await backend.runGit([
          'rev-parse',
          '--is-inside-work-tree',
        ]);
        expect(textResult.exitCode, 0);
        expect((textResult.stdout as String).trim(), 'true');

        final blobId = await repo.writeObject(
          GitBlob(utf8.encode('raw bytes')),
        );
        final binaryResult = await backend.runGit([
          'cat-file',
          'blob',
          blobId.hex,
        ], binaryOutput: true);
        expect(binaryResult.stdout, isA<Uint8List>());
        expect(utf8.decode(binaryResult.stdout as Uint8List), 'raw bytes');

        final unchecked = await backend.runGit([
          'rev-parse',
          '--verify',
          'refs/heads/does-not-exist',
        ], checkExitCode: false);
        expect(unchecked.exitCode, isNonZero);

        await expectLater(
          backend.runGit([
            'rev-parse',
            '--verify',
            'refs/heads/does-not-exist',
          ]),
          throwsA(
            isA<GitProcessException>().having(
              (error) => error.exitCode,
              'exitCode',
              isNonZero,
            ),
          ),
        );
      },
      skip: nativeGitSkip,
    );
  });
}

Future<GitObjectId> _makeCommit(
  GitRepository repo,
  String label, {
  required List<GitObjectId> parents,
}) async {
  final blobId = await repo.writeObject(GitBlob(utf8.encode('$label\n')));
  final treeId = await repo.writeObject(
    GitTree(
      entries: [
        GitTreeEntry(
          name: '$label.txt',
          mode: GitFileMode.regularFile,
          objectId: blobId,
        ),
      ],
    ),
  );
  return await repo.createCommit(
    GitCommit(
      treeId: treeId,
      parentIds: parents,
      author: _signature(),
      committer: _signature(),
      message: '$label\n',
    ),
  );
}

GitSignature _signature() => GitSignature(
  name: 'Test User',
  email: 'test@example.com',
  timestamp: DateTime.utc(2026),
  timezone: '+0000',
);

String? _nativeGitSkipReason() {
  try {
    final result = Process.runSync('git', ['--version']);
    if (result.exitCode == 0) return null;
    return 'git exited with code ${result.exitCode}';
  } on ProcessException catch (error) {
    return 'git executable unavailable: ${error.message}';
  }
}
