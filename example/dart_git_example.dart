import 'dart:io';

import 'package:dart_git/dart_git.dart';

/// Demonstrates an end-to-end repository workflow using the pure-Dart backend:
/// init, stage, status, commit, branch, checkout, diff, tag, and history walk.
///
/// Pass `GitBackendType.native` to `GitRepository.init` to run the same
/// workflow through an installed native `git` executable.
Future<void> main() async {
  final workspace = await Directory.systemTemp.createTemp('dart_git_example_');
  try {
    // 1. Initialize a repository (pure-Dart backend by default).
    final repository = await GitRepository.init(workspace);
    final signature = GitSignature(
      name: 'Example Author',
      email: 'author@example.test',
      timestamp: DateTime.utc(2026, 1, 15, 10, 30),
      timezone: '+0000',
    );

    // 2. Create working-tree files and inspect status.
    await File('${workspace.path}/README.md').writeAsString('# Demo\n');
    final sourceDir = Directory('${workspace.path}/lib');
    await sourceDir.create(recursive: true);
    await File('${sourceDir.path}/app.dart')
        .writeAsString("String greet() => 'hello';\n");

    final beforeStage = await repository.status();
    stdout.writeln(
      'Untracked before stage: '
      '${beforeStage.entries.map((entry) => entry.path).toList()}',
    );

    // 3. Stage files, build a tree from the index, and commit to main.
    await repository.stage('README.md');
    await repository.stage('lib');
    final initialTreeId = await repository.writeIndexTree();
    final initialCommitId = await repository.createCommit(
      GitCommit(
        treeId: initialTreeId,
        author: signature,
        committer: signature,
        message: 'Initial commit\n',
      ),
      updateRef: 'refs/heads/main',
    );
    stdout.writeln('Initial commit: $initialCommitId');

    // 4. Create and check out a feature branch, then commit a change.
    await repository.createBranch('feature', target: initialCommitId);
    await repository.checkoutBranch('feature');
    await File('${sourceDir.path}/app.dart')
        .writeAsString("String greet() => 'hello, dart_git';\n");
    await repository.stage('lib/app.dart');
    final featureTreeId = await repository.writeIndexTree();
    final featureCommitId = await repository.createCommit(
      GitCommit(
        treeId: featureTreeId,
        parentIds: [initialCommitId],
        author: signature,
        committer: signature,
        message: 'Update greeting on feature branch\n',
      ),
      updateRef: 'refs/heads/feature',
      expectedOld: initialCommitId,
    );

    // 5. Tag the commit, diff commits, and walk history.
    await repository.createTag(
      'v0.1.0',
      featureCommitId,
      tagger: signature,
      message: 'Release v0.1.0\n',
    );

    final diff = await repository.diffCommits(initialCommitId, featureCommitId);
    stdout.writeln(
      'Changed files: ${diff.entries.map((e) => e.path).toList()}',
    );

    final history = await repository.walkHistory();
    stdout.writeln('History (${history.length} commits):');
    for (final commit in history) {
      stdout.writeln('  - ${commit.message.trim()}');
    }

    // 6. Switch back to main and verify working tree state is restored.
    await repository.checkoutBranch('main');
    final mainContent = await File('${sourceDir.path}/app.dart').readAsString();
    stdout.writeln('main lib/app.dart: ${mainContent.trim()}');
  } finally {
    if (workspace.existsSync()) {
      await workspace.delete(recursive: true);
    }
  }
}
