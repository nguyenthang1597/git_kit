import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:git_kit/src/core/git_object_id.dart';
import 'package:git_kit/src/index/git_index.dart';
import 'package:git_kit/src/objects/git_object.dart';
import 'package:git_kit/src/objects/git_object_type.dart';
import 'package:git_kit/src/repository/git_backend.dart';
import 'package:git_kit/src/repository/git_config.dart';
import 'package:git_kit/src/repository/git_exception.dart';
import 'package:git_kit/src/repository/git_head.dart';
import 'package:git_kit/src/repository/git_io_utils.dart';
import 'package:git_kit/src/repository/git_named_ref.dart';
import 'package:git_kit/src/repository/git_reference.dart';
import 'package:git_kit/src/repository/git_remote.dart';
import 'package:git_kit/src/repository/git_remote_config.dart';

/// Git object storage delegated to the installed `git` executable.
class NativeGitBackend implements GitBackend {
  new({required this.directory, this.commandTimeout, this.executable = 'git'}) {
    if (commandTimeout != null && commandTimeout! <= Duration.zero) {
      throw ArgumentError.value(
        commandTimeout,
        'commandTimeout',
        'Must be greater than Duration.zero.',
      );
    }
  }

  /// Optional maximum runtime for each native `git` subprocess invocation.
  ///
  /// When exceeded, the subprocess is terminated and [GitProcessException] is
  /// thrown with [GitProcessException.timedOut] set to `true`.
  final Duration? commandTimeout;
  final Directory directory;

  /// Executable name or path invoked for Git commands (defaults to `'git'`).
  final String executable;

  GitHashAlgorithm? _cachedHashAlgorithm;

  @override
  Future<GitRemote> addRemote(
    String name,
    String url, {
    String? pushUrl,
    List<String>? fetchRefspecs,
  }) async {
    validateRemoteName(name);
    validateRemoteUrl(url);
    if (pushUrl != null) validateRemoteUrl(pushUrl, argumentName: 'pushUrl');
    final refspecs = (fetchRefspecs ?? [defaultRemoteFetchRefspec(name)])
      ..forEach(validateRefspec);
    if (await getRemote(name) != null) {
      throw GitRemoteConflictException(name, 'The remote already exists.');
    }

    await runGit([
      'config',
      '--local',
      '--replace-all',
      '--',
      'remote.$name.url',
      url,
    ]);
    if (pushUrl != null) {
      await runGit([
        'config',
        '--local',
        '--replace-all',
        '--',
        'remote.$name.pushurl',
        pushUrl,
      ]);
    }
    for (final refspec in refspecs) {
      await runGit([
        'config',
        '--local',
        '--add',
        '--',
        'remote.$name.fetch',
        refspec,
      ]);
    }
    return GitRemote(
      name: name,
      url: url,
      pushUrl: pushUrl,
      fetchRefspecs: refspecs,
    );
  }

  @override
  Future<void> addWorktree(
    Directory path, {
    String? branch,
    GitObjectId? commitId,
    bool createBranch = false,
  }) async {
    if (createBranch && branch == null) {
      throw ArgumentError.value(
        branch,
        'branch',
        'Creating a branch requires a branch name.',
      );
    }
    if (branch != null) validateBranchName(branch);
    if (branch != null && !createBranch && commitId != null) {
      throw ArgumentError(
        'commitId cannot be provided when checking out an existing branch.',
      );
    }
    if (commitId != null) {
      requireRefIdAlgorithm(commitId, await hashAlgorithm);
    }

    final arguments = <String>['worktree', 'add', '--quiet'];
    if (createBranch) {
      arguments.addAll(['-b', branch!, '--', path.absolute.path]);
      if (commitId != null) arguments.add(commitId.hex);
    } else if (branch != null) {
      arguments.addAll(['--', path.absolute.path, branch]);
    } else {
      arguments.addAll(['--detach', '--', path.absolute.path]);
      if (commitId != null) arguments.add(commitId.hex);
    }
    await runGit(arguments);
  }

  @override
  Future<void> createRef(String name, GitObjectId id) async {
    GitReferenceName.validate(name);
    final algorithm = await hashAlgorithm;
    requireRefIdAlgorithm(id, algorithm);
    final zeroId = List<String>.filled(algorithm.digestLength * 2, '0').join();
    await runGit(['update-ref', '--no-deref', name, id.hex, zeroId]);
  }

  @override
  Future<bool> deleteRef(String name, {GitObjectId? expectedOld}) async {
    GitReferenceName.validate(name);
    if (expectedOld != null) {
      requireRefIdAlgorithm(expectedOld, await hashAlgorithm);
    }
    final current = await readRef(name);
    if (current == null) return false;
    if (expectedOld != null && current != expectedOld) {
      throw GitReferenceConflictException(
        name,
        'The reference does not match the expected old object ID.',
      );
    }
    try {
      await runGit(['update-ref', '--no-deref', '-d', name, current.hex]);
    } on GitProcessException catch (error) {
      if (error.stderr.contains('is at') ||
          error.stderr.contains('cannot lock ref')) {
        throw GitReferenceConflictException(name, error.message);
      }
      rethrow;
    }
    return true;
  }

  @override
  Future<void> fetch({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool prune = false,
    bool tags = false,
  }) async {
    validateRemoteTarget(remote);
    refspecs.forEach(validateRefspec);
    await runGit(
      [
        'fetch',
        '--quiet',
        if (prune) '--prune',
        if (tags) '--tags',
        '--',
        remote,
        ...refspecs,
      ],
      environment: const {'GIT_TERMINAL_PROMPT': '0'},
    );
  }

  @override
  Future<void> garbageCollect() async {
    await runGit(['gc']);
  }

  @override
  Future<String?> getConfig(String key) async {
    final parsedKey = GitConfigKey.parse(key);
    final result = await runGit([
      'config',
      '--local',
      '--null',
      '--get-all',
      parsedKey.canonicalName,
    ], checkExitCode: false);
    final output = result.stdout as String;
    if (result.exitCode == 1 && output.isEmpty) return null;
    if (result.exitCode != 0) {
      throw GitProcessException(
        arguments: [
          'config',
          '--local',
          '--null',
          '--get-all',
          parsedKey.canonicalName,
        ],
        stderr: result.stderr as String,
        exitCode: result.exitCode,
      );
    }

    final values = output.split('\x00');
    if (values.isNotEmpty && values.last.isEmpty) values.removeLast();
    return values.isEmpty ? null : values.last;
  }

  @override
  Future<GitRemote?> getRemote(String name) async {
    validateRemoteName(name);
    for (final remote in await listRemotes()) {
      if (remote.name == name) return remote;
    }
    return null;
  }

  @override
  Future<GitHashAlgorithm> get hashAlgorithm async {
    final cached = _cachedHashAlgorithm;
    if (cached != null) return cached;
    final result = await runGit(['rev-parse', '--show-object-format']);
    try {
      return _cachedHashAlgorithm = GitHashAlgorithm.parse(
        (result.stdout as String).trim(),
      );
    } on FormatException catch (error) {
      throw UnsupportedGitFormatException(error.message);
    }
  }

  @override
  Future<void> initialize({
    GitHashAlgorithm hashAlgorithm = GitHashAlgorithm.sha1,
    String? initialBranch,
  }) async {
    if (initialBranch != null) validateBranchName(initialBranch);
    _cachedHashAlgorithm = null;
    await directory.create(recursive: true);
    await runGit([
      'init',
      '--quiet',
      if (hashAlgorithm == GitHashAlgorithm.sha256) '--object-format=sha256',
      if (initialBranch != null) '--initial-branch=$initialBranch',
    ]);
  }

  @override
  Future<bool> get isRepository async {
    if (!directory.existsSync()) return false;
    final result = await runGit([
      'rev-parse',
      '--git-dir',
    ], checkExitCode: false);
    return result.exitCode == 0;
  }

  @override
  Future<List<GitNamedRef>> listRefs(String prefix) async {
    if (!prefix.startsWith('refs/') || !prefix.endsWith('/')) {
      throw ArgumentError.value(prefix, 'prefix');
    }
    final result = await runGit([
      'for-each-ref',
      '--format=%(refname)%00%(objectname)',
      prefix,
    ]);
    final refs = <GitNamedRef>[];
    final algorithm = await hashAlgorithm;
    for (final line in (result.stdout as String).split('\n')) {
      if (line.isEmpty) continue;
      final fields = line.split('\x00');
      if (fields.length != 2 || !fields[0].startsWith(prefix)) {
        throw GitReferenceFormatException(
          prefix,
          'Malformed ref listing returned by Git.',
        );
      }
      try {
        refs.add(
          GitNamedRef(
            name: fields[0],
            id: GitObjectId.parse(fields[1], algorithm: algorithm),
          ),
        );
      } on FormatException catch (error) {
        throw GitReferenceFormatException(
          fields[0],
          'Malformed object ID returned by Git: ${error.message}',
        );
      }
    }
    return refs;
  }

  @override
  Future<List<GitRemote>> listRemotes() async {
    const arguments = [
      'config',
      '--local',
      '--null',
      '--get-regexp',
      r'^remote\.',
    ];
    final result = await runGit(arguments, checkExitCode: false);
    final output = result.stdout as String;
    if (result.exitCode == 1 && output.isEmpty) return [];
    if (result.exitCode != 0) {
      throw GitProcessException(
        arguments: arguments,
        stderr: result.stderr as String,
        exitCode: result.exitCode,
      );
    }

    final entries = output.split('\x00');
    if (entries.isNotEmpty && entries.last.isEmpty) entries.removeLast();
    final entriesByRemote = <String, Map<String, List<String>>>{};
    for (final entry in entries) {
      if (entry.isEmpty) continue;
      final separator = entry.indexOf('\n');
      final rawKey = separator < 0 ? entry : entry.substring(0, separator);
      final value = separator < 0 ? '' : entry.substring(separator + 1);
      final key = GitConfigKey.parse(rawKey);
      if (key.section != 'remote' || key.subsection == null) continue;
      final remoteEntries = entriesByRemote.putIfAbsent(
        key.subsection!,
        () => <String, List<String>>{},
      );
      remoteEntries.putIfAbsent(key.name, () => <String>[]).add(value);
    }
    return buildRemotesFromConfig(entriesByRemote);
  }

  @override
  Future<void> push({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool force = false,
    bool tags = false,
    bool delete = false,
  }) async {
    validateRemoteTarget(remote);
    if (delete && refspecs.isEmpty) {
      throw ArgumentError.value(
        refspecs,
        'refspecs',
        'Deleting remote refs requires at least one refspec.',
      );
    }
    refspecs.forEach(validateRefspec);
    await runGit(
      [
        'push',
        '--quiet',
        if (force) '--force',
        if (tags) '--tags',
        if (delete) '--delete',
        '--',
        remote,
        ...refspecs,
      ],
      environment: const {'GIT_TERMINAL_PROMPT': '0'},
    );
  }

  @override
  Stream<List<int>> readBlobStream(GitObjectId id) async* {
    _requireAlgorithm(id, await hashAlgorithm);
    final arguments = ['cat-file', 'blob', id.hex];
    final process = await _startGit(arguments);

    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    var completed = false;
    var timedOut = false;
    final timeout = commandTimeout;
    final timer = timeout == null
        ? null
        : Timer(timeout, () {
            timedOut = true;
            process.kill();
          });
    try {
      await _closeStdinQuietly(process);
      await for (final chunk in process.stdout) {
        if (chunk.isNotEmpty) yield chunk;
      }
      final stderr = await stderrFuture;
      final exitCode = await process.exitCode;
      completed = true;
      if (timedOut) {
        throw GitProcessException(
          arguments: arguments,
          exitCode: exitCode,
          stderr: _timeoutStderr(timeout!, stderr),
          timedOut: true,
        );
      }
      if (exitCode != 0) {
        throw GitProcessException(
          arguments: arguments,
          exitCode: exitCode,
          stderr: stderr,
        );
      }
    } finally {
      timer?.cancel();
      if (!completed) {
        process.kill();
        await _closeStdinQuietly(process);
        await process.exitCode;
        await stderrFuture.catchError((Object _) => '');
      }
    }
  }

  @override
  Future<GitHead> readHead() async {
    final target = await readSymbolicRef('HEAD');
    if (target != null) {
      return GitHead(target: target, objectId: await resolveRef(target));
    }
    final objectId = await resolveRef('HEAD');
    if (objectId == null) {
      throw const GitReferenceFormatException(
        'HEAD',
        'HEAD is missing or points to a missing object.',
      );
    }
    return GitHead(target: null, objectId: objectId);
  }

  @override
  Future<GitIndex> readIndex() async {
    final file = await _indexFile();
    final algorithm = await hashAlgorithm;
    if (!file.existsSync()) return GitIndex(hashAlgorithm: algorithm);
    return GitIndex.decode(await file.readAsBytes(), algorithm: algorithm);
  }

  @override
  Future<GitStoredObject?> readObject(GitObjectId id) async {
    _requireAlgorithm(id, await hashAlgorithm);
    final result = await runGit(
      ['cat-file', '--batch'],
      input: ascii.encode('${id.hex}\n'),
      binaryOutput: true,
      checkExitCode: false,
    );
    if (result.exitCode != 0) {
      throw GitProcessException(
        arguments: ['cat-file', '--batch'],
        stderr: result.stderr as String,
        exitCode: result.exitCode,
      );
    }

    final bytes = _bytes(result.stdout);
    final lineEnd = bytes.indexOf(10);
    if (lineEnd < 0) {
      throw GitObjectFormatException(
        'Invalid cat-file response for $id.',
        objectId: id,
      );
    }
    late final String header;
    try {
      header = ascii.decode(bytes.sublist(0, lineEnd));
    } on FormatException catch (error) {
      throw GitObjectFormatException(
        'Invalid cat-file header for $id.',
        cause: error,
        objectId: id,
      );
    }
    if (header == '${id.hex} missing') return null;

    final fields = header.split(' ');
    if (fields.length != 3 || fields[0] != id.hex) {
      throw GitObjectFormatException(
        'Invalid cat-file response for $id: $header',
        objectId: id,
      );
    }
    final type = _parseType(fields[1]);
    final size = int.tryParse(fields[2]);
    if (size == null || bytes.length < lineEnd + 1 + size + 1) {
      throw GitObjectFormatException(
        'Invalid cat-file object size for $id.',
        objectId: id,
      );
    }
    final content = bytes.sublist(lineEnd + 1, lineEnd + 1 + size);
    if (hashGitObjectContent(type, content, algorithm: id.algorithm) != id) {
      throw GitObjectFormatException(
        'Object hash does not match $id.',
        objectId: id,
      );
    }
    return GitStoredObject(id: id, type: type, content: content);
  }

  @override
  Future<GitObjectId?> readRef(String name) async {
    GitReferenceName.validate(name);
    final symbolic = await runGit([
      'symbolic-ref',
      '--quiet',
      name,
    ], checkExitCode: false);
    if (symbolic.exitCode == 0) {
      throw UnsupportedGitFormatException(
        'Symbolic reference "$name" is not supported by this operation yet.',
      );
    }
    if (symbolic.exitCode != 1) {
      throw GitProcessException(
        arguments: ['symbolic-ref', '--quiet', name],
        stderr: symbolic.stderr as String,
        exitCode: symbolic.exitCode,
      );
    }

    final result = await runGit([
      'rev-parse',
      '--verify',
      '--quiet',
      '--end-of-options',
      name,
    ], checkExitCode: false);
    final output = (result.stdout as String).trim();
    if (result.exitCode == 1 && output.isEmpty) return null;
    if (result.exitCode != 0) {
      throw GitProcessException(
        arguments: [
          'rev-parse',
          '--verify',
          '--quiet',
          '--end-of-options',
          name,
        ],
        stderr: result.stderr as String,
        exitCode: result.exitCode,
      );
    }
    try {
      return GitObjectId.parse(output, algorithm: await hashAlgorithm);
    } on FormatException catch (error) {
      throw GitReferenceFormatException(
        name,
        'Malformed reference returned by Git: ${error.message}',
      );
    }
  }

  @override
  Future<String?> readSymbolicRef(String name) async {
    _validateRefOrHead(name);
    final result = await runGit([
      'symbolic-ref',
      '--quiet',
      name,
    ], checkExitCode: false);
    if (result.exitCode == 0) {
      final target = (result.stdout as String).trim();
      _validateRefOrHead(target);
      return target;
    }
    if (result.exitCode == 1) return null;
    throw GitProcessException(
      arguments: ['symbolic-ref', '--quiet', name],
      stderr: result.stderr as String,
      exitCode: result.exitCode,
    );
  }

  @override
  Future<bool> removeRemote(String name) async {
    validateRemoteName(name);
    if (await getRemote(name) == null) return false;
    await runGit(['remote', 'remove', '--', name]);
    return true;
  }

  @override
  Future<void> removeWorktree(Directory path, {bool force = false}) async {
    await runGit([
      'worktree',
      'remove',
      if (force) '--force',
      '--',
      path.absolute.path,
    ]);
  }

  @override
  Future<void> repack() async {
    await runGit(['repack', '-a', '-d']);
  }

  @override
  Future<GitObjectId?> resolveRef(String name) async {
    _validateRefOrHead(name);
    final result = await runGit([
      'rev-parse',
      '--verify',
      '--quiet',
      '--end-of-options',
      name,
    ], checkExitCode: false);
    if (result.exitCode == 1) return null;
    if (result.exitCode != 0) {
      throw GitProcessException(
        arguments: [
          'rev-parse',
          '--verify',
          '--quiet',
          '--end-of-options',
          name,
        ],
        stderr: result.stderr as String,
        exitCode: result.exitCode,
      );
    }
    try {
      return GitObjectId.parse(
        (result.stdout as String).trim(),
        algorithm: await hashAlgorithm,
      );
    } on FormatException catch (error) {
      throw GitReferenceFormatException(
        name,
        'Malformed object ID returned by Git: ${error.message}',
      );
    }
  }

  @override
  Future<void> setConfig(String key, String value) async {
    if (value.contains('\x00')) {
      throw ArgumentError.value(value, 'value', 'Cannot contain NUL');
    }
    final parsedKey = GitConfigKey.parse(key);
    await runGit([
      'config',
      '--local',
      '--replace-all',
      '--',
      parsedKey.canonicalName,
      value,
    ]);
    if (parsedKey.section == 'extensions' &&
        parsedKey.subsection == null &&
        parsedKey.name == 'objectformat') {
      _cachedHashAlgorithm = null;
    }
  }

  @override
  Future<void> setHeadDetached(GitObjectId id) async {
    requireRefIdAlgorithm(id, await hashAlgorithm);
    if (await readObject(id) == null) throw GitObjectNotFoundException(id);
    await runGit(['update-ref', '--no-deref', 'HEAD', id.hex]);
  }

  @override
  Future<GitRemote> setRemotePushUrl(String name, String? pushUrl) async {
    validateRemoteName(name);
    if (pushUrl != null) validateRemoteUrl(pushUrl, argumentName: 'pushUrl');
    if (await getRemote(name) == null) {
      throw GitRemoteNotFoundException(name);
    }
    if (pushUrl == null) {
      final arguments = [
        'config',
        '--local',
        '--unset-all',
        '--',
        'remote.$name.pushurl',
      ];
      final result = await runGit(arguments, checkExitCode: false);
      if (result.exitCode != 0 && result.exitCode != 5) {
        throw GitProcessException(
          arguments: arguments,
          stderr: result.stderr as String,
          exitCode: result.exitCode,
        );
      }
    } else {
      await runGit([
        'config',
        '--local',
        '--replace-all',
        '--',
        'remote.$name.pushurl',
        pushUrl,
      ]);
    }
    return await getRemote(name) ?? GitRemote(name: name, url: null);
  }

  @override
  Future<GitRemote> setRemoteUrl(String name, String url) async {
    validateRemoteName(name);
    validateRemoteUrl(url);
    if (await getRemote(name) == null) {
      throw GitRemoteNotFoundException(name);
    }
    await runGit([
      'config',
      '--local',
      '--replace-all',
      '--',
      'remote.$name.url',
      url,
    ]);
    return (await getRemote(name))!;
  }

  @override
  Future<void> setSymbolicRef(String name, String target) async {
    _validateRefOrHead(name);
    _validateRefOrHead(target);
    await runGit(['symbolic-ref', name, target]);
  }

  @override
  Future<void> updateRef(
    String name,
    GitObjectId id, {
    GitObjectId? expectedOld,
  }) async {
    GitReferenceName.validate(name);
    final algorithm = await hashAlgorithm;
    requireRefIdAlgorithm(id, algorithm);
    if (expectedOld != null) requireRefIdAlgorithm(expectedOld, algorithm);
    final current = await readRef(name);
    if (current == null) throw GitReferenceNotFoundException(name);
    if (expectedOld != null && current != expectedOld) {
      throw GitReferenceConflictException(
        name,
        'The reference does not match the expected old object ID.',
      );
    }
    try {
      await runGit(['update-ref', '--no-deref', name, id.hex, current.hex]);
    } on GitProcessException catch (error) {
      if (error.stderr.contains('is at') ||
          error.stderr.contains('cannot lock ref')) {
        throw GitReferenceConflictException(name, error.message);
      }
      rethrow;
    }
  }

  @override
  Future<GitObjectId> writeBlobStream(
    Stream<List<int>> content, {
    required int size,
  }) async {
    if (size < 0) throw ArgumentError.value(size, 'size');
    const arguments = ['hash-object', '-w', '-t', 'blob', '--stdin'];
    final process = await _startGit(arguments);

    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    var bytesWritten = 0;
    var completed = false;
    var timedOut = false;
    final timeout = commandTimeout;
    final timer = timeout == null
        ? null
        : Timer(timeout, () {
            timedOut = true;
            process.kill();
          });

    Stream<List<int>> validatedContent() async* {
      await for (final chunk in content) {
        if (chunk.length > size - bytesWritten) {
          throw ArgumentError.value(
            size,
            'size',
            'Content stream emitted more than the declared size.',
          );
        }
        bytesWritten += chunk.length;
        yield chunk;
      }
      if (bytesWritten != size) {
        throw ArgumentError.value(
          size,
          'size',
          'Content stream emitted $bytesWritten bytes.',
        );
      }
    }

    try {
      try {
        await process.stdin.addStream(validatedContent());
      } on SocketException {
        // Child process may have exited early or been killed on timeout.
      } on IOException {
        // The child process may have closed its stdin pipe early.
      }
      await _closeStdinQuietly(process);
      final output = await stdoutFuture;
      final stderr = await stderrFuture;
      final exitCode = await process.exitCode;
      completed = true;
      if (timedOut) {
        throw GitProcessException(
          arguments: arguments,
          exitCode: exitCode,
          stderr: _timeoutStderr(timeout!, stderr),
          timedOut: true,
        );
      }
      if (exitCode != 0) {
        throw GitProcessException(
          arguments: arguments,
          exitCode: exitCode,
          stderr: stderr,
        );
      }
      return GitObjectId.parse(output.trim(), algorithm: await hashAlgorithm);
    } on Object catch (_) {
      if (!completed) {
        process.kill();
        await _closeStdinQuietly(process);
        await process.exitCode;
        await stdoutFuture.catchError((Object _) => '');
        await stderrFuture.catchError((Object _) => '');
      }
      rethrow;
    } finally {
      timer?.cancel();
    }
  }

  @override
  Future<void> writeIndex(GitIndex index) async {
    final algorithm = await hashAlgorithm;
    if (index.hashAlgorithm != algorithm) {
      throw UnsupportedGitFormatException(
        'Index uses ${index.hashAlgorithm.gitName}, but repository uses '
        '${algorithm.gitName}.',
      );
    }
    await writeGitIndexFile(await _indexFile(), index);
  }

  @override
  Future<GitObjectId> writeObject(GitObject object) async {
    final algorithm = await hashAlgorithm;
    object.validateHashAlgorithm(algorithm);
    final result = await runGit([
      'hash-object',
      '-w',
      '-t',
      object.type.name,
      '--stdin',
    ], input: object.encode());
    final output = result.stdout is String
        ? result.stdout as String
        : ascii.decode(_bytes(result.stdout));
    final id = GitObjectId.parse(output.trim(), algorithm: algorithm);
    if (id != object.idFor(algorithm)) {
      throw GitObjectFormatException(
        'Git returned an unexpected object ID: $id',
        objectId: id,
      );
    }
    return id;
  }

  /// Executes the configured `git` executable with [arguments] in [directory].
  ///
  /// Honors [executable] and [commandTimeout], throwing [GitProcessException]
  /// when the command times out or (when [checkExitCode] is `true`) exits with
  /// a non-zero status code.
  ///
  /// When [binaryOutput] is `true`, [ProcessResult.stdout] is a [Uint8List];
  /// otherwise it is decoded as UTF-8.
  Future<ProcessResult> runGit(
    List<String> arguments, {
    List<int>? input,
    Map<String, String>? environment,
    bool binaryOutput = false,
    bool checkExitCode = true,
  }) async {
    final process = await _startGit(arguments, environment: environment);
    final stdoutBuilder = BytesBuilder(copy: false);
    final stderrBuffer = StringBuffer();
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();

    final stdoutSubscription = process.stdout.listen(
      stdoutBuilder.add,
      onDone: () {
        if (!stdoutDone.isCompleted) stdoutDone.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!stdoutDone.isCompleted) {
          stdoutDone.completeError(error, stackTrace);
        }
      },
    );
    final stderrSubscription = process.stderr
        .transform(utf8.decoder)
        .listen(
          stderrBuffer.write,
          onDone: () {
            if (!stderrDone.isCompleted) stderrDone.complete();
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!stderrDone.isCompleted) {
              stderrDone.completeError(error, stackTrace);
            }
          },
        );

    final timeout = commandTimeout;
    var timedOut = false;
    Timer? timer;
    if (timeout != null) {
      timer = Timer(timeout, () {
        timedOut = true;
        process.kill();
        if (!stdoutDone.isCompleted) stdoutDone.complete();
        if (!stderrDone.isCompleted) stderrDone.complete();
      });
    }

    try {
      if (input != null) {
        try {
          process.stdin.add(input);
        } on Object {
          // The process may have exited before reading stdin.
        }
      }
      await _closeStdinQuietly(process);

      await Future.wait([stdoutDone.future, stderrDone.future]);
      if (timedOut) {
        await stdoutSubscription.cancel();
        await stderrSubscription.cancel();
        final exitCode = await process.exitCode.timeout(
          const Duration(milliseconds: 200),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
        throw GitProcessException(
          arguments: arguments,
          exitCode: exitCode,
          stderr: _timeoutStderr(timeout!, stderrBuffer.toString()),
          timedOut: true,
        );
      }

      final exitCode = await process.exitCode;
      final stdoutBytes = stdoutBuilder.takeBytes();
      final stderr = stderrBuffer.toString();
      final result = ProcessResult(
        process.pid,
        exitCode,
        binaryOutput ? stdoutBytes : utf8.decode(stdoutBytes),
        stderr,
      );
      if (checkExitCode && result.exitCode != 0) {
        throw GitProcessException(
          arguments: arguments,
          stderr: result.stderr as String,
          exitCode: result.exitCode,
        );
      }
      return result;
    } on Object {
      if (!timedOut) {
        process.kill();
        await _closeStdinQuietly(process);
      }
      await stdoutSubscription.cancel();
      await stderrSubscription.cancel();
      rethrow;
    } finally {
      timer?.cancel();
    }
  }

  Future<File> _indexFile() async {
    final result = await runGit(['rev-parse', '--git-path', 'index']);
    final path = (result.stdout as String).trim();
    final resolvedPath = isAbsoluteFilePath(path)
        ? path
        : '${directory.path}${Platform.pathSeparator}$path';
    return File(resolvedPath);
  }

  static void _validateRefOrHead(String name) {
    if (name == 'HEAD') return;
    GitReferenceName.validate(name);
  }

  Future<Process> _startGit(
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    try {
      return await Process.start(
        executable,
        arguments,
        workingDirectory: directory.path,
        environment: environment,
      );
    } on ProcessException catch (error) {
      throw GitProcessException(
        arguments: arguments,
        exitCode: error.errorCode,
        stderr: '',
        cause: error,
      );
    }
  }

  static Future<void> _closeStdinQuietly(Process process) async {
    try {
      await process.stdin.close();
    } on Object {
      // The process may already have closed its input pipe.
    }
  }

  static String _timeoutStderr(Duration timeout, String stderr) {
    final trimmed = stderr.trim();
    final prefix = 'Git subprocess exceeded timeout of $timeout.';
    return trimmed.isEmpty ? prefix : '$prefix $trimmed';
  }

  static Uint8List _bytes(Object? value) =>
      Uint8List.fromList(value! as List<int>);
  static GitObjectType _parseType(String value) =>
      GitObjectType.values.firstWhere(
        (type) => type.name == value,
        orElse: () {
          throw UnsupportedGitFormatException(
            'Unsupported Git object type: $value',
          );
        },
      );
  static void _requireAlgorithm(GitObjectId id, GitHashAlgorithm algorithm) {
    if (id.algorithm != algorithm) {
      throw UnsupportedGitFormatException(
        'Object ID uses ${id.algorithm.gitName}, but repository uses '
        '${algorithm.gitName}.',
      );
    }
  }
}
