import 'dart:convert';
import 'dart:io';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  final nativeGitSkip = _nativeGitSkipReason();
  final sha256GitSkip = _sha256GitSkipReason();
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'dart_git_remote_test_',
    );
  });

  tearDown(() async {
    if (temporaryDirectory.existsSync()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  test(
    'pure-Dart backend configures, lists, updates, and removes remotes',
    () async {
      final repository = await GitRepository.init(temporaryDirectory);
      await repository.setConfig('user.name', 'Dart Remote User');
      await repository.setConfig('remote.pushdefault', 'origin');

      expect(await repository.listRemotes(), isEmpty);
      expect(await repository.getRemote('origin'), isNull);

      final origin = await repository.addRemote(
        'origin',
        'https://example.test/origin.git',
      );
      expect(
        origin,
        GitRemote(
          name: 'origin',
          url: 'https://example.test/origin.git',
          fetchRefspecs: const ['+refs/heads/*:refs/remotes/origin/*'],
        ),
      );
      expect(origin.effectivePushUrl, 'https://example.test/origin.git');

      final upstream = await repository.addRemote(
        'team/upstream.one',
        'https://example.test/upstream.git',
        pushUrl: 'ssh://git@example.test/upstream.git',
        fetchRefspecs: const [
          '+refs/heads/main:refs/remotes/team/upstream.one/main',
          '+refs/tags/*:refs/tags/*',
        ],
      );
      expect(upstream.pushUrl, 'ssh://git@example.test/upstream.git');
      expect(upstream.effectivePushUrl, 'ssh://git@example.test/upstream.git');
      expect(upstream.fetchRefspecs, const [
        '+refs/heads/main:refs/remotes/team/upstream.one/main',
        '+refs/tags/*:refs/tags/*',
      ]);

      expect(await repository.listRemotes(), [origin, upstream]);
      expect(await repository.getRemote('origin'), origin);
      expect(await repository.getRemote('team/upstream.one'), upstream);

      await expectLater(
        repository.addRemote('origin', 'https://example.test/duplicate.git'),
        throwsA(
          isA<GitRemoteConflictException>().having(
            (error) => error.remote,
            'remote',
            'origin',
          ),
        ),
      );

      final updatedOrigin = await repository.setRemoteUrl(
        'origin',
        'https://example.test/origin-v2.git',
      );
      expect(updatedOrigin.url, 'https://example.test/origin-v2.git');
      expect(updatedOrigin.fetchRefspecs, origin.fetchRefspecs);

      final withPushUrl = await repository.setRemotePushUrl(
        'origin',
        'ssh://git@example.test/origin-push.git',
      );
      expect(withPushUrl.pushUrl, 'ssh://git@example.test/origin-push.git');
      expect(
        withPushUrl.effectivePushUrl,
        'ssh://git@example.test/origin-push.git',
      );

      final clearedPushUrl = await repository.setRemotePushUrl('origin', null);
      expect(clearedPushUrl.pushUrl, isNull);
      expect(
        clearedPushUrl.effectivePushUrl,
        'https://example.test/origin-v2.git',
      );

      await expectLater(
        repository.setRemoteUrl('missing', 'https://example.test/x.git'),
        throwsA(
          isA<GitRemoteNotFoundException>().having(
            (error) => error.remote,
            'remote',
            'missing',
          ),
        ),
      );
      await expectLater(
        repository.setRemotePushUrl('missing', 'https://example.test/x.git'),
        throwsA(isA<GitRemoteNotFoundException>()),
      );

      final commitId = await _writeCommit(repository, 'remote ref target');
      await repository.createRef(
        'refs/remotes/team/upstream.one/main',
        commitId,
      );
      expect(await repository.listRemoteBranches(remote: 'team/upstream.one'), [
        GitNamedRef(name: 'main', id: commitId),
      ]);
      expect(await repository.listRemoteBranches(), [
        GitNamedRef(name: 'team/upstream.one/main', id: commitId),
      ]);

      expect(await repository.removeRemote('team/upstream.one'), isTrue);
      expect(await repository.removeRemote('team/upstream.one'), isFalse);
      expect(await repository.getRemote('team/upstream.one'), isNull);
      expect(await repository.listRemoteBranches(), isEmpty);
      expect(
        Directory('${temporaryDirectory.path}/.git/refs/remotes/team')
            .existsSync(),
        isFalse,
      );

      expect(await repository.listRemotes(), [clearedPushUrl]);
      expect(await repository.getConfig('user.name'), 'Dart Remote User');
      expect(await repository.getConfig('remote.pushdefault'), 'origin');
    },
  );

  test('validates remote names, URLs, and refspecs', () async {
    final repository = await GitRepository.init(temporaryDirectory);

    for (final invalidName in [
      '',
      '-origin',
      'bad name',
      '../escape',
      'origin.lock',
      'origin.',
      '@',
      'a\nb',
      'a\x00b',
    ]) {
      await expectLater(
        repository.addRemote(invalidName, 'https://example.test/repo.git'),
        throwsArgumentError,
        reason: 'Expected remote name "$invalidName" to be rejected',
      );
      await expectLater(repository.getRemote(invalidName), throwsArgumentError);
      await expectLater(
        repository.listRemoteBranches(remote: invalidName),
        throwsArgumentError,
      );
    }

    for (final invalidUrl in ['', '   ', 'https://a\nb', 'https://a\x00b']) {
      await expectLater(
        repository.addRemote('origin', invalidUrl),
        throwsArgumentError,
      );
    }

    for (final invalidRefspec in ['', '   ', '-flag', 'a\nb', 'a\x00b']) {
      await expectLater(
        repository.addRemote(
          'origin',
          'https://example.test/repo.git',
          fetchRefspecs: [invalidRefspec],
        ),
        throwsArgumentError,
      );
    }
  });

  test('pure-Dart backend rejects native-only transport operations', () async {
    final repository = await GitRepository.init(temporaryDirectory);

    await expectLater(
      repository.fetch(),
      throwsA(
        isA<GitOperationNotSupportedException>().having(
          (error) => error.operation,
          'operation',
          'fetch',
        ),
      ),
    );
    await expectLater(
      repository.push(),
      throwsA(
        isA<GitOperationNotSupportedException>().having(
          (error) => error.operation,
          'operation',
          'push',
        ),
      ),
    );
  });

  test(
    'remote configuration interoperates between pure-Dart and native backends',
    () async {
      final nativeRepo = await GitRepository.init(
        temporaryDirectory,
        backend: GitBackendType.native,
      );
      final dartRepo = await GitRepository.open(temporaryDirectory);

      await dartRepo.addRemote(
        'origin',
        'https://example.test/dart-origin.git',
        pushUrl: 'ssh://git@example.test/dart-push.git',
      );
      await nativeRepo.addRemote(
        'upstream.two',
        'https://example.test/native-upstream.git',
        fetchRefspecs: const [
          '+refs/heads/main:refs/remotes/upstream.two/main',
          '+refs/heads/release/*:refs/remotes/upstream.two/release/*',
        ],
      );

      final nativeRemotes = await nativeRepo.listRemotes();
      final dartRemotes = await dartRepo.listRemotes();
      expect(nativeRemotes, dartRemotes);
      expect(nativeRemotes.map((remote) => remote.name), [
        'origin',
        'upstream.two',
      ]);

      final updated = await nativeRepo.setRemotePushUrl('origin', null);
      expect(updated.pushUrl, isNull);
      expect(await dartRepo.getRemote('origin'), updated);

      final updatedUrl = await nativeRepo.setRemoteUrl(
        'origin',
        'https://example.test/native-updated.git',
      );
      expect(await dartRepo.getRemote('origin'), updatedUrl);

      await expectLater(
        nativeRepo.addRemote('origin', 'https://example.test/conflict.git'),
        throwsA(isA<GitRemoteConflictException>()),
      );
      await expectLater(
        nativeRepo.setRemoteUrl('absent', 'https://example.test/x.git'),
        throwsA(isA<GitRemoteNotFoundException>()),
      );

      expect(await nativeRepo.removeRemote('origin'), isTrue);
      expect(await nativeRepo.removeRemote('origin'), isFalse);
      expect(await dartRepo.getRemote('origin'), isNull);
    },
    skip: nativeGitSkip,
  );

  test('native backend pushes and fetches branches, tags, force updates, '
      'deletions, and prune against local bare repositories', () async {
    final barePrimary = Directory('${temporaryDirectory.path}/primary.git');
    final barePushTarget = Directory(
      '${temporaryDirectory.path}/push_target.git',
    );
    final repoADir = Directory('${temporaryDirectory.path}/repo_a');
    final repoBDir = Directory('${temporaryDirectory.path}/repo_b');

    await _initBareRepository(barePrimary);
    await _initBareRepository(barePushTarget);

    final repoA = await GitRepository.init(
      repoADir,
      backend: GitBackendType.native,
    );
    await repoA.addRemote('origin', barePrimary.path);

    final commit1 = await _writeCommit(repoA, 'initial commit');
    await repoA.createRef('refs/heads/main', commit1);
    await repoA.setHeadSymbolic('refs/heads/main');
    final tagId = await repoA.createTag(
      'v1.0.0',
      commit1,
      tagger: _testSignature,
      message: 'Release v1.0.0\n',
    );

    await repoA.push(refspecs: const ['refs/heads/main:refs/heads/main']);
    await repoA.push(tags: true);

    final bareDart = await GitRepository.open(barePrimary);
    expect(await bareDart.readRef('refs/heads/main'), commit1);
    expect(await bareDart.readRef('refs/tags/v1.0.0'), tagId);
    expect((await bareDart.requireCommit(commit1)).message, 'initial commit\n');

    final repoB = await GitRepository.init(
      repoBDir,
      backend: GitBackendType.native,
    );
    await repoB.addRemote('origin', barePrimary.path);
    await repoB.fetch(tags: true);

    expect(await repoB.listRemoteBranches(remote: 'origin'), [
      GitNamedRef(name: 'main', id: commit1),
    ]);
    expect(await repoB.listTags(), [GitNamedRef(name: 'v1.0.0', id: tagId)]);

    // Verify pure-Dart backend can read objects fetched by native Git.
    final repoBDart = await GitRepository.open(repoBDir);
    expect(
      (await repoBDart.requireCommit(commit1)).message,
      'initial commit\n',
    );
    expect(await repoBDart.readRef('refs/remotes/origin/main'), commit1);

    // Push a topic branch from A, then verify non-fast-forward rejection
    // and force push from B.
    final topicA = await _writeCommit(
      repoA,
      'topic from A',
      parentIds: [commit1],
    );
    await repoA.createBranch('topic', target: topicA);
    await repoA.push(refspecs: const ['refs/heads/topic:refs/heads/topic']);
    await repoA.fetch();
    expect(await repoA.readRef('refs/remotes/origin/topic'), topicA);

    final topicB = await _writeCommit(
      repoB,
      'divergent topic from B',
      parentIds: [commit1],
    );
    await repoB.createBranch('topic', target: topicB);
    await expectLater(
      repoB.push(refspecs: const ['refs/heads/topic:refs/heads/topic']),
      throwsA(isA<GitProcessException>()),
    );
    await repoB.push(
      refspecs: const ['refs/heads/topic:refs/heads/topic'],
      force: true,
    );
    expect(await bareDart.readRef('refs/heads/topic'), topicB);

    // Delete remote branch and prune remote-tracking ref in A.
    await expectLater(repoB.push(delete: true), throwsArgumentError);
    await repoB.push(delete: true, refspecs: const ['topic']);
    expect(await bareDart.readRef('refs/heads/topic'), isNull);

    await repoA.fetch(prune: true);
    expect(await repoA.readRef('refs/remotes/origin/topic'), isNull);

    // Verify pushUrl routes pushes to a different repository than fetch url.
    await repoA.setRemotePushUrl('origin', barePushTarget.path);
    await repoA.push(refspecs: const ['refs/heads/main:refs/heads/mirrored']);
    final pushTargetDart = await GitRepository.open(barePushTarget);
    expect(await pushTargetDart.readRef('refs/heads/mirrored'), commit1);
    expect(await bareDart.readRef('refs/heads/mirrored'), isNull);

    // Fetch directly by path without a configured remote name.
    await repoB.fetch(
      remote: barePushTarget.path,
      refspecs: const ['refs/heads/mirrored:refs/remotes/direct/mirrored'],
    );
    expect(await repoB.readRef('refs/remotes/direct/mirrored'), commit1);
  }, skip: nativeGitSkip);

  test(
    'native backend pushes and fetches SHA-256 commits across bare repos',
    () async {
      const algorithm = GitHashAlgorithm.sha256;
      final bareDir = Directory('${temporaryDirectory.path}/sha256_bare.git');
      final srcDir = Directory('${temporaryDirectory.path}/sha256_src');
      final dstDir = Directory('${temporaryDirectory.path}/sha256_dst');

      await _initBareRepository(bareDir, hashAlgorithm: algorithm);
      final srcRepo = await GitRepository.init(
        srcDir,
        backend: GitBackendType.native,
        hashAlgorithm: algorithm,
      );
      await srcRepo.addRemote('origin', bareDir.path);
      final commitId = await _writeCommit(srcRepo, 'sha256 remote commit');
      expect(commitId.algorithm, algorithm);
      await srcRepo.createRef('refs/heads/main', commitId);
      await srcRepo.push(refspecs: const ['refs/heads/main:refs/heads/main']);

      final dstRepo = await GitRepository.init(
        dstDir,
        backend: GitBackendType.native,
        hashAlgorithm: algorithm,
      );
      await dstRepo.addRemote('origin', bareDir.path);
      await dstRepo.fetch();

      final dstDart = await GitRepository.open(dstDir);
      expect(await dstDart.hashAlgorithm, algorithm);
      expect(await dstDart.readRef('refs/remotes/origin/main'), commitId);
      expect(
        (await dstDart.requireCommit(commitId)).message,
        'sha256 remote commit\n',
      );
    },
    skip: sha256GitSkip,
  );

  test('native backend fetches over controlled local HTTP fixture including '
      'authentication failures and configured auth headers', () async {
    final bareDir = Directory('${temporaryDirectory.path}/http_bare.git');
    final srcDir = Directory('${temporaryDirectory.path}/http_src');
    final publicClientDir = Directory('${temporaryDirectory.path}/http_pub');
    final authClientDir = Directory('${temporaryDirectory.path}/http_auth');

    await _initBareRepository(bareDir);
    final srcRepo = await GitRepository.init(
      srcDir,
      backend: GitBackendType.native,
    );
    final commitId = await _writeCommit(srcRepo, 'served over local HTTP');
    await srcRepo.createRef('refs/heads/main', commitId);
    await srcRepo.addRemote('origin', bareDir.path);
    await srcRepo.push(refspecs: const ['refs/heads/main:refs/heads/main']);

    final updateInfo = await Process.run('git', [
      '-C',
      bareDir.path,
      'update-server-info',
    ]);
    expect(updateInfo.exitCode, 0, reason: '${updateInfo.stderr}');

    final expectedAuthHeader =
        'Basic ${base64Encode(utf8.encode('tester:secret-token'))}';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      try {
        final path = request.uri.path;
        String? relativePath;
        if (path.startsWith('/public/repo.git/')) {
          relativePath = path.substring('/public/repo.git/'.length);
        } else if (path.startsWith('/protected/repo.git/')) {
          final auth = request.headers.value(HttpHeaders.authorizationHeader);
          if (auth != expectedAuthHeader) {
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..headers.set(
                HttpHeaders.wwwAuthenticateHeader,
                'Basic realm="dart_git"',
              );
            await request.response.close();
            return;
          }
          relativePath = path.substring('/protected/repo.git/'.length);
        }

        if (relativePath == null ||
            relativePath.contains('..') ||
            relativePath.startsWith('/')) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }

        final file = File(
          '${bareDir.path}${Platform.pathSeparator}'
          '${relativePath.split('/').join(Platform.pathSeparator)}',
        );
        if (!file.existsSync()) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }

        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.binary
          ..add(await file.readAsBytes());
        await request.response.close();
      } on Object {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      }
    });

    try {
      final baseUrl = 'http://127.0.0.1:${server.port}';

      final publicClient = await GitRepository.init(
        publicClientDir,
        backend: GitBackendType.native,
      );
      await publicClient.addRemote('origin', '$baseUrl/public/repo.git');
      await publicClient.fetch();
      expect(await publicClient.readRef('refs/remotes/origin/main'), commitId);

      final publicDart = await GitRepository.open(publicClientDir);
      expect(
        (await publicDart.requireCommit(commitId)).message,
        'served over local HTTP\n',
      );

      final authClient = await GitRepository.init(
        authClientDir,
        backend: GitBackendType.native,
      );
      await authClient.addRemote('origin', '$baseUrl/protected/repo.git');

      // Without credentials, GIT_TERMINAL_PROMPT=0 ensures fetch fails
      // promptly instead of blocking for interactive input.
      await expectLater(
        authClient.fetch(),
        throwsA(isA<GitProcessException>()),
      );

      await authClient.setConfig(
        'http.extraHeader',
        'Authorization: $expectedAuthHeader',
      );
      await authClient.fetch();
      expect(await authClient.readRef('refs/remotes/origin/main'), commitId);
    } finally {
      await server.close(force: true);
    }
  }, skip: nativeGitSkip);
}

final _testSignature = GitSignature(
  name: 'Remote Test',
  email: 'remote@example.test',
  timestamp: DateTime.utc(2024),
  timezone: '+0000',
);

Future<GitObjectId> _writeCommit(
  GitRepository repository,
  String message, {
  List<GitObjectId> parentIds = const [],
}) async {
  final blobId = await repository.writeObject(GitBlob.text('$message\n'));
  final treeId = await repository.writeObject(
    GitTree(
      entries: [
        GitTreeEntry(
          name: 'note.txt',
          mode: GitFileMode.regularFile,
          objectId: blobId,
        ),
      ],
    ),
  );
  return await repository.writeObject(
    GitCommit(
      treeId: treeId,
      parentIds: parentIds,
      author: _testSignature,
      committer: _testSignature,
      message: '$message\n',
    ),
  );
}

Future<void> _initBareRepository(
  Directory directory, {
  GitHashAlgorithm hashAlgorithm = GitHashAlgorithm.sha1,
}) async {
  await directory.create(recursive: true);
  final result = await Process.run('git', [
    'init',
    '--bare',
    '--quiet',
    if (hashAlgorithm == GitHashAlgorithm.sha256) '--object-format=sha256',
    directory.path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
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
    'dart_git_sha256_remote_probe_',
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
