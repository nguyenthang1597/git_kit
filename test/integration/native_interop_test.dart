import 'dart:io';

import 'package:dart_git/dart_git.dart';
import 'package:test/test.dart';

void main() {
  final gitVersion = _detectGitVersion();
  final nativeGitSkip = gitVersion == null
      ? 'Native Git executable is unavailable.'
      : null;
  final sha256GitSkip = _sha256GitSkipReason(gitVersion);
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'dart_git_interop_test_',
    );
  });

  tearDown(() async {
    if (temporaryDirectory.existsSync()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  test('pure-Dart repository passes native git fsck, log, status, branch, tag, '
      'and remote checks', () async {
    final repository = await GitRepository.init(temporaryDirectory);
    final signature = GitSignature(
      name: 'Interop Author',
      email: 'interop@example.test',
      timestamp: DateTime.utc(2026, 3, 1, 9, 15),
      timezone: '+0000',
    );

    await repository.setConfig('user.name', 'Interop Author');
    await repository.setConfig('user.email', 'interop@example.test');
    await repository.addRemote(
      'origin',
      'https://example.test/org/project.git',
    );

    final nestedDir = Directory('${temporaryDirectory.path}/src/core');
    await nestedDir.create(recursive: true);
    await File('${temporaryDirectory.path}/README.md')
        .writeAsString('# Interop\n');
    await File('${nestedDir.path}/engine.dart')
        .writeAsString('const version = 1;\n');

    await repository.stage('README.md');
    await repository.stage('src');
    final tree1 = await repository.writeIndexTree();
    final commit1 = await repository.createCommit(
      GitCommit(
        treeId: tree1,
        author: signature,
        committer: signature,
        message: 'Initial pure-Dart commit\n',
      ),
      updateRef: 'refs/heads/main',
    );

    await repository.createBranch('topic', target: commit1);
    await repository.checkoutBranch('topic');
    await File('${nestedDir.path}/engine.dart')
        .writeAsString('const version = 2;\n');
    await repository.stage('src/core/engine.dart');
    final tree2 = await repository.writeIndexTree();
    final commit2 = await repository.createCommit(
      GitCommit(
        treeId: tree2,
        parentIds: [commit1],
        author: signature,
        committer: signature,
        message: 'Second commit on topic\n',
      ),
      updateRef: 'refs/heads/topic',
      expectedOld: commit1,
    );
    await repository.createTag(
      'v2.0.0',
      commit2,
      tagger: signature,
      message: 'Annotated tag v2.0.0\n',
    );

    // Native git fsck must validate every object, tree, commit, tag, and ref.
    final fsck = await _runGit(temporaryDirectory, [
      'fsck',
      '--full',
      '--strict',
    ]);
    expect(fsck.exitCode, 0, reason: fsck.stderr as String);

    // Native git status must see a completely clean worktree and index.
    final status = await _runGit(temporaryDirectory, ['status', '--porcelain']);
    expect(status.exitCode, 0);
    expect((status.stdout as String).trim(), isEmpty);

    // Native git log must see both commits in order.
    final log = await _runGit(temporaryDirectory, ['log', '--format=%H %s']);
    expect(log.exitCode, 0);
    expect((log.stdout as String).trim().split('\n'), [
      '${commit2.hex} Second commit on topic',
      '${commit1.hex} Initial pure-Dart commit',
    ]);

    // Native git tag & remote must see pure-Dart tags and remotes.
    final tagVerify = await _runGit(temporaryDirectory, [
      'rev-parse',
      'v2.0.0^{commit}',
    ]);
    expect(tagVerify.exitCode, 0);
    expect((tagVerify.stdout as String).trim(), commit2.hex);

    final remoteUrl = await _runGit(temporaryDirectory, [
      'remote',
      'get-url',
      'origin',
    ]);
    expect(remoteUrl.exitCode, 0);
    expect(
      (remoteUrl.stdout as String).trim(),
      'https://example.test/org/project.git',
    );
  }, skip: nativeGitSkip);

  test('pure-Dart backend reads native-Git packed repositories, index v4, '
      'linked worktrees, and quoted config', () async {
    final mainRepo = Directory('${temporaryDirectory.path}/main');
    final linkedWorktree = Directory('${temporaryDirectory.path}/linked');
    await mainRepo.create();

    await _mustRunGit(mainRepo, ['init', '-b', 'main']);
    await _mustRunGit(mainRepo, ['config', 'core.autocrlf', 'false']);
    await _mustRunGit(mainRepo, ['config', 'user.name', 'Native User']);
    await _mustRunGit(mainRepo, [
      'config',
      'user.email',
      'native@example.test',
    ]);
    await _mustRunGit(mainRepo, [
      'config',
      'custom.sub "quoted".key',
      'value with spaces',
    ]);

    final dataFile = File('${mainRepo.path}/notes.txt');
    for (var step = 1; step <= 6; step++) {
      await dataFile.writeAsString(
        '${List<String>.filled(80, 'line $step shared text').join('\n')}\n',
      );
      await _mustRunGit(mainRepo, ['add', 'notes.txt']);
      await _mustRunGit(mainRepo, ['commit', '-m', 'Commit $step']);
    }
    await _mustRunGit(mainRepo, [
      'tag',
      '-a',
      'release-6',
      '-m',
      'Native annotated tag',
    ]);
    await _mustRunGit(mainRepo, ['update-index', '--index-version=4']);
    await _mustRunGit(mainRepo, ['repack', '-a', '-d', '-f']);
    await _mustRunGit(mainRepo, [
      'worktree',
      'add',
      '-b',
      'linked-branch',
      linkedWorktree.path,
    ]);

    // Pure-Dart opens packed main repo, reads index v4, config, and deltas.
    final dartMain = await GitRepository.open(mainRepo);
    expect(
      await dartMain.getConfig('custom.sub "quoted".key'),
      'value with spaces',
    );
    final index = await dartMain.readIndex();
    expect(index.version, 4);
    expect(index.entries.map((entry) => entry.path), ['notes.txt']);

    final headCommitId = await dartMain.resolveRef('HEAD');
    expect(headCommitId, isNotNull);
    final history = await dartMain.walkHistory();
    expect(history, hasLength(6));
    expect(history.first.message.trim(), 'Commit 6');
    expect(history.last.message.trim(), 'Commit 1');

    final blob = await dartMain.readCommitPath(headCommitId!, 'notes.txt');
    expect(blob, isA<GitBlob>());
    expect((blob! as GitBlob).text, contains('line 6 shared text'));

    // Pure-Dart opens linked worktree via .git file + commondir.
    final dartLinked = await GitRepository.open(linkedWorktree);
    final linkedHead = await dartLinked.readHead();
    expect(linkedHead.target, 'refs/heads/linked-branch');
    expect(linkedHead.objectId, headCommitId);
    expect((await dartLinked.status()).isClean, isTrue);
  }, skip: nativeGitSkip);

  test(
    'SHA-256 pure-Dart repository passes native git fsck and packed reads',
    () async {
      final repository = await GitRepository.init(
        temporaryDirectory,
        hashAlgorithm: GitHashAlgorithm.sha256,
      );
      final signature = GitSignature(
        name: 'SHA256 User',
        email: 'sha256@example.test',
        timestamp: DateTime.utc(2026, 3, 2),
        timezone: '+0000',
      );

      await File('${temporaryDirectory.path}/hello.txt')
          .writeAsString('sha256 interop\n');
      await repository.stage('hello.txt');
      final treeId = await repository.writeIndexTree();
      final commitId = await repository.createCommit(
        GitCommit(
          treeId: treeId,
          author: signature,
          committer: signature,
          message: 'SHA-256 commit\n',
        ),
        updateRef: 'refs/heads/main',
      );
      expect(commitId.algorithm, GitHashAlgorithm.sha256);

      final fsck = await _runGit(temporaryDirectory, [
        'fsck',
        '--full',
        '--strict',
      ]);
      expect(fsck.exitCode, 0, reason: fsck.stderr as String);

      await _mustRunGit(temporaryDirectory, ['repack', '-a', '-d']);
      final reopened = await GitRepository.open(temporaryDirectory);
      expect(await reopened.hashAlgorithm, GitHashAlgorithm.sha256);
      final commit = await reopened.requireCommit(commitId);
      expect(commit.message, 'SHA-256 commit\n');
      final blob = await reopened.readCommitPath(commitId, 'hello.txt');
      expect((blob! as GitBlob).text, 'sha256 interop\n');
    },
    skip: sha256GitSkip,
  );
}

Future<ProcessResult> _runGit(Directory directory, List<String> arguments) =>
    Process.run('git', arguments, workingDirectory: directory.path);

Future<ProcessResult> _mustRunGit(
  Directory directory,
  List<String> arguments,
) async {
  final result = await _runGit(directory, arguments);
  if (result.exitCode != 0) {
    fail(
      'git ${arguments.join(' ')} failed (${result.exitCode}): '
      '${result.stderr}',
    );
  }
  return result;
}

({int major, int minor})? _detectGitVersion() {
  try {
    final result = Process.runSync('git', ['--version']);
    if (result.exitCode != 0) return null;
    final match = RegExp(r'git version (\d+)\.(\d+)')
        .firstMatch(result.stdout as String);
    if (match == null) return null;
    return (
      major: int.parse(match.group(1)!),
      minor: int.parse(match.group(2)!),
    );
  } on ProcessException {
    return null;
  }
}

String? _sha256GitSkipReason(({int major, int minor})? version) {
  if (version == null) return 'Native Git executable is unavailable.';
  if (version.major < 2 || (version.major == 2 && version.minor < 29)) {
    return 'Installed Git ${version.major}.${version.minor} does not support '
        'SHA-256 repositories (requires Git 2.29+).';
  }
  final probe = Directory.systemTemp.createTempSync('dart_git_sha256_probe_');
  try {
    final result = Process.runSync('git', [
      'init',
      '--quiet',
      '--object-format=sha256',
    ], workingDirectory: probe.path);
    if (result.exitCode == 0) return null;
    return 'Installed Git does not support SHA-256 repositories.';
  } finally {
    if (probe.existsSync()) probe.deleteSync(recursive: true);
  }
}
