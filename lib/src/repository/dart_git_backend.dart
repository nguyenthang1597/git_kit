import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:git_kit/src/core/git_object_id.dart';
import 'package:git_kit/src/index/git_index.dart';
import 'package:git_kit/src/objects/git_object.dart';
import 'package:git_kit/src/objects/git_object_type.dart';
import 'package:git_kit/src/objects/git_pack.dart';
import 'package:git_kit/src/repository/git_backend.dart';
import 'package:git_kit/src/repository/git_config.dart';
import 'package:git_kit/src/repository/git_exception.dart';
import 'package:git_kit/src/repository/git_head.dart';
import 'package:git_kit/src/repository/git_io_utils.dart';
import 'package:git_kit/src/repository/git_named_ref.dart';
import 'package:git_kit/src/repository/git_reference.dart';
import 'package:git_kit/src/repository/git_remote.dart';
import 'package:git_kit/src/repository/git_remote_config.dart';

/// Git loose-object storage implemented with Dart's filesystem and zlib APIs.
class DartGitBackend implements GitBackend {
  new({required this.directory, this.objectDirectory});

  final Directory directory;

  /// Optional primary object directory override, taking precedence over
  /// `GIT_OBJECT_DIRECTORY` and the repository's configured object directory.
  final Directory? objectDirectory;

  static final _gitDirFilePattern = RegExp(r'^gitdir:\s*(.+)$');
  static final _looseBlobHeaderPattern = RegExp(r'^blob ([0-9]+)$');
  static final _looseObjectHeaderPattern = RegExp(
    r'^(blob|tree|commit|tag) ([0-9]+)$',
  );
  static final _sha1LooseRefPattern = RegExp(r'^([0-9a-f]{40})\n?$');
  static final _sha256LooseRefPattern = RegExp(r'^([0-9a-f]{64})\n?$');
  static final _symbolicRefPattern = RegExp(r'^ref: (.+)\n?$');
  static int _tempFileCounter = 0;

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

    final configFile = await _configFile();
    final original = configFile.existsSync()
        ? await configFile.readAsString()
        : '';
    final existing = DartGitConfigDocument.getSubsectionEntries(
      original,
      'remote',
    );
    if (existing.containsKey(name)) {
      throw GitRemoteConflictException(name, 'The remote already exists.');
    }

    var updated = DartGitConfigDocument.setValue(
      original,
      GitConfigKey.parse('remote.$name.url'),
      url,
    );
    if (pushUrl != null) {
      updated = DartGitConfigDocument.setValue(
        updated,
        GitConfigKey.parse('remote.$name.pushurl'),
        pushUrl,
      );
    }
    final fetchKey = GitConfigKey.parse('remote.$name.fetch');
    for (final refspec in refspecs) {
      updated = DartGitConfigDocument.addValue(updated, fetchKey, refspec);
    }
    await configFile.writeAsString(updated, flush: true);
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
    throw const GitOperationNotSupportedException('addWorktree');
  }

  @override
  Future<void> createRef(String name, GitObjectId id) async {
    GitReferenceName.validate(name);
    requireRefIdAlgorithm(id, await hashAlgorithm);
    final referenceFile = await _referenceFile(name);
    await referenceFile.parent.create(recursive: true);

    await withLooseReferenceLock<void>(
      name: name,
      referenceFile: referenceFile,
      action: (lockFile) async {
        if (referenceFile.existsSync()) {
          throw GitReferenceConflictException(
            name,
            'The reference already exists.',
          );
        }
        await lockFile.writeAsString('${id.hex}\n', flush: true);
        await lockFile.rename(referenceFile.path);
      },
    );
  }

  @override
  Future<bool> deleteRef(String name, {GitObjectId? expectedOld}) async {
    GitReferenceName.validate(name);
    if (expectedOld != null) {
      requireRefIdAlgorithm(expectedOld, await hashAlgorithm);
    }
    final referenceFile = await _referenceFile(name);
    await referenceFile.parent.create(recursive: true);

    return await withLooseReferenceLock<bool>(
      name: name,
      referenceFile: referenceFile,
      action: (lockFile) async {
        if (!referenceFile.existsSync()) return false;
        final current = _parseLooseRef(
          name,
          await referenceFile.readAsString(),
          await hashAlgorithm,
        );
        if (expectedOld != null && current != expectedOld) {
          throw GitReferenceConflictException(
            name,
            'The reference does not match the expected old object ID.',
          );
        }
        await referenceFile.delete();
        return true;
      },
    );
  }

  @override
  Future<void> fetch({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool prune = false,
    bool tags = false,
  }) async {
    throw const GitOperationNotSupportedException('fetch');
  }

  @override
  Future<void> garbageCollect() async {
    throw const GitOperationNotSupportedException('garbage collection');
  }

  @override
  Future<String?> getConfig(String key) async {
    final parsedKey = GitConfigKey.parse(key);
    final configFile = await _configFile();
    if (!configFile.existsSync()) return null;
    return DartGitConfigDocument.getValue(
      await configFile.readAsString(),
      parsedKey,
    );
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
    final objectFormat = await getConfig('extensions.objectFormat');
    if (objectFormat == null || objectFormat.isEmpty) {
      return _cachedHashAlgorithm = GitHashAlgorithm.sha1;
    }
    try {
      return _cachedHashAlgorithm = GitHashAlgorithm.parse(objectFormat);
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
    if (await isRepository) {
      final existingAlgorithm = await this.hashAlgorithm;
      if (existingAlgorithm != hashAlgorithm) {
        throw UnsupportedGitFormatException(
          'Repository uses ${existingAlgorithm.gitName}, not '
          '${hashAlgorithm.gitName}.',
        );
      }
      return;
    }
    await _worktreeGitDirectory.create(recursive: true);
    await (await _objectStoreDirectory(_worktreeGitDirectory))
        .create(recursive: true);
    await Directory('${_worktreeGitDirectory.path}/refs/heads')
        .create(recursive: true);
    await Directory('${_worktreeGitDirectory.path}/refs/tags')
        .create(recursive: true);
    final headFile = File('${_worktreeGitDirectory.path}/HEAD');
    if (!headFile.existsSync()) {
      final branch = initialBranch ?? 'main';
      await headFile.writeAsString('ref: refs/heads/$branch\n', flush: true);
    }
    final configFile = File('${_worktreeGitDirectory.path}/config');
    if (!configFile.existsSync()) {
      final repositoryFormatVersion = hashAlgorithm == GitHashAlgorithm.sha1
          ? 0
          : 1;
      final extensionConfig = hashAlgorithm == GitHashAlgorithm.sha1
          ? ''
          : '[extensions]\n\tobjectFormat = sha256\n';
      await configFile.writeAsString(
        '[core]\n'
        '\trepositoryformatversion = $repositoryFormatVersion\n'
        '\tfilemode = true\n'
        '\tbare = false\n'
        '\tlogallrefupdates = true\n'
        '$extensionConfig',
        flush: true,
      );
    } else {
      final configuredAlgorithm = await this.hashAlgorithm;
      if (configuredAlgorithm != hashAlgorithm) {
        throw UnsupportedGitFormatException(
          'Repository config uses ${configuredAlgorithm.gitName}, not '
          '${hashAlgorithm.gitName}.',
        );
      }
    }
  }

  @override
  Future<bool> get isRepository async {
    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory == null) return false;
    final objectDirectory = await _objectStoreDirectory(gitDirectory);
    return File('${gitDirectory.path}/HEAD').existsSync() &&
        objectDirectory.existsSync();
  }

  @override
  Future<List<GitNamedRef>> listRefs(String prefix) async {
    if (!prefix.startsWith('refs/') || !prefix.endsWith('/')) {
      throw ArgumentError.value(prefix, 'prefix');
    }
    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory == null) {
      throw GitRepositoryNotFoundException(directory.path);
    }
    final commonDirectory = await _commonGitDirectory(gitDirectory);
    final refsDirectory = Directory(
      '${commonDirectory.path}${Platform.pathSeparator}refs',
    );
    if (!refsDirectory.existsSync()) return [];

    final refs = <GitNamedRef>[];
    await for (final entity in refsDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File || entity.path.endsWith('.lock')) continue;
      final relativePath = entity.path.substring(refsDirectory.path.length + 1);
      final name =
          'refs/${relativePath.split(Platform.pathSeparator).join('/')}';
      if (!name.startsWith(prefix)) continue;
      GitReferenceName.validate(name);
      final id = await resolveRef(name);
      if (id != null) refs.add(GitNamedRef(name: name, id: id));
    }
    refs.sort((left, right) => left.name.compareTo(right.name));
    return refs;
  }

  @override
  Future<List<GitRemote>> listRemotes() async {
    final configFile = await _configFile();
    if (!configFile.existsSync()) return [];
    final content = await configFile.readAsString();
    return buildRemotesFromConfig(
      DartGitConfigDocument.getSubsectionEntries(content, 'remote'),
    );
  }

  @override
  Future<void> push({
    String remote = 'origin',
    List<String> refspecs = const [],
    bool force = false,
    bool tags = false,
    bool delete = false,
  }) async {
    throw const GitOperationNotSupportedException('push');
  }

  @override
  Stream<List<int>> readBlobStream(GitObjectId id) async* {
    _requireAlgorithm(id, await hashAlgorithm);
    final objectsDirectory = await _objectsDirectory();
    final looseFile = await _findLooseObjectFile(
      id,
      objectsDirectory,
      visitedObjectDirectories: <String>{},
    );
    if (looseFile != null) {
      await for (final chunk in _streamLooseBlob(looseFile, id)) {
        yield chunk;
      }
      return;
    }

    final stored = await readObject(id);
    if (stored == null) throw GitObjectNotFoundException(id);
    if (stored.type != GitObjectType.blob) {
      throw GitObjectFormatException(
        'Object $id is ${stored.type.name}, not a blob.',
        objectId: id,
      );
    }
    if (stored.content.isNotEmpty) yield stored.content;
  }

  @override
  Future<GitHead> readHead() async {
    final value = await _readRefValue('HEAD', allowHead: true);
    if (value == null) {
      throw const GitReferenceFormatException('HEAD', 'HEAD is missing.');
    }
    final target = value.symbolicTarget;
    if (target != null) {
      return GitHead(target: target, objectId: await resolveRef(target));
    }
    return GitHead(target: null, objectId: value.objectId);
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
    return await _readObject(
      id,
      await _objectsDirectory(),
      excludedPackPaths: const {},
      visitedObjectDirectories: <String>{},
      activeDeltaBaseIds: {id},
    );
  }

  @override
  Future<GitObjectId?> readRef(String name) async {
    GitReferenceName.validate(name);
    final value = await _readRefValue(name);
    if (value?.symbolicTarget != null) {
      throw UnsupportedGitFormatException(
        'Symbolic reference "$name" must be resolved with resolveRef.',
      );
    }
    return value?.objectId;
  }

  @override
  Future<String?> readSymbolicRef(String name) async {
    _validateRefOrHead(name);
    return (await _readRefValue(name, allowHead: true))?.symbolicTarget;
  }

  @override
  Future<bool> removeRemote(String name) async {
    validateRemoteName(name);
    final configFile = await _configFile();
    if (!configFile.existsSync()) return false;
    final original = await configFile.readAsString();
    final existing = DartGitConfigDocument.getSubsectionEntries(
      original,
      'remote',
    );
    if (!existing.containsKey(name)) return false;

    final updated = DartGitConfigDocument.removeSection(
      original,
      'remote',
      name,
    );
    await configFile.writeAsString(updated, flush: true);

    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory != null) {
      final commonDirectory = await _commonGitDirectory(gitDirectory);
      final remotesRoot = Directory(
        '${commonDirectory.path}${Platform.pathSeparator}refs'
        '${Platform.pathSeparator}remotes',
      );
      final remoteRefsDirectory = Directory(
        '${remotesRoot.path}${Platform.pathSeparator}'
        '${name.split('/').join(Platform.pathSeparator)}',
      );
      if (remoteRefsDirectory.existsSync()) {
        await remoteRefsDirectory.delete(recursive: true);
        await _pruneEmptyDirectories(
          remoteRefsDirectory.parent,
          stopAt: remotesRoot,
        );
      }
    }
    return true;
  }

  @override
  Future<void> removeWorktree(Directory path, {bool force = false}) async {
    throw const GitOperationNotSupportedException('removeWorktree');
  }

  @override
  Future<void> repack() async {
    throw const GitOperationNotSupportedException('repack');
  }

  @override
  Future<GitObjectId?> resolveRef(String name) async {
    _validateRefOrHead(name);
    final visited = <String>{};
    var current = name;
    while (true) {
      if (!visited.add(current)) {
        throw GitReferenceFormatException(
          current,
          'Symbolic reference cycle detected.',
        );
      }
      final value = await _readRefValue(current, allowHead: current == 'HEAD');
      if (value == null) return null;
      if (value.objectId != null) return value.objectId;
      current = value.symbolicTarget!;
    }
  }

  @override
  Future<void> setConfig(String key, String value) async {
    final parsedKey = GitConfigKey.parse(key);
    final configFile = await _configFile();
    final original = configFile.existsSync()
        ? await configFile.readAsString()
        : '';
    final updated = DartGitConfigDocument.setValue(original, parsedKey, value);
    await configFile.writeAsString(updated, flush: true);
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
    final headFile = await _referenceFile('HEAD', allowHead: true);
    await withLooseReferenceLock<void>(
      name: 'HEAD',
      referenceFile: headFile,
      action: (lockFile) async {
        await lockFile.writeAsString('${id.hex}\n', flush: true);
        await lockFile.rename(headFile.path);
      },
    );
  }

  @override
  Future<GitRemote> setRemotePushUrl(String name, String? pushUrl) async {
    validateRemoteName(name);
    if (pushUrl != null) validateRemoteUrl(pushUrl, argumentName: 'pushUrl');
    final configFile = await _configFile();
    final original = configFile.existsSync()
        ? await configFile.readAsString()
        : '';
    final existing = DartGitConfigDocument.getSubsectionEntries(
      original,
      'remote',
    );
    if (!existing.containsKey(name)) {
      throw GitRemoteNotFoundException(name);
    }
    final key = GitConfigKey.parse('remote.$name.pushurl');
    final updated = pushUrl == null
        ? DartGitConfigDocument.unsetAll(original, key)
        : DartGitConfigDocument.setValue(original, key, pushUrl);
    await configFile.writeAsString(updated, flush: true);
    return _remoteFromConfigContent(updated, name) ??
        GitRemote(name: name, url: null);
  }

  @override
  Future<GitRemote> setRemoteUrl(String name, String url) async {
    validateRemoteName(name);
    validateRemoteUrl(url);
    final configFile = await _configFile();
    final original = configFile.existsSync()
        ? await configFile.readAsString()
        : '';
    final existing = DartGitConfigDocument.getSubsectionEntries(
      original,
      'remote',
    );
    if (!existing.containsKey(name)) {
      throw GitRemoteNotFoundException(name);
    }
    final updated = DartGitConfigDocument.setValue(
      original,
      GitConfigKey.parse('remote.$name.url'),
      url,
    );
    await configFile.writeAsString(updated, flush: true);
    return _remoteFromConfigContent(updated, name)!;
  }

  @override
  Future<void> setSymbolicRef(String name, String target) async {
    _validateRefOrHead(name);
    _validateRefOrHead(target);
    final referenceFile = await _referenceFile(name, allowHead: true);
    await referenceFile.parent.create(recursive: true);
    await withLooseReferenceLock<void>(
      name: name,
      referenceFile: referenceFile,
      action: (lockFile) async {
        await lockFile.writeAsString('ref: $target\n', flush: true);
        await lockFile.rename(referenceFile.path);
      },
    );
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
    final referenceFile = await _referenceFile(name);
    await referenceFile.parent.create(recursive: true);

    await withLooseReferenceLock<void>(
      name: name,
      referenceFile: referenceFile,
      action: (lockFile) async {
        if (!referenceFile.existsSync()) {
          throw GitReferenceNotFoundException(name);
        }
        final current = _parseLooseRef(
          name,
          await referenceFile.readAsString(),
          algorithm,
        );
        if (expectedOld != null && current != expectedOld) {
          throw GitReferenceConflictException(
            name,
            'The reference does not match the expected old object ID.',
          );
        }
        await lockFile.writeAsString('${id.hex}\n', flush: true);
        await lockFile.rename(referenceFile.path);
      },
    );
  }

  @override
  Future<GitObjectId> writeBlobStream(
    Stream<List<int>> content, {
    required int size,
  }) async {
    if (size < 0) {
      throw ArgumentError.value(size, 'size', 'Must be nonnegative.');
    }
    final algorithm = await hashAlgorithm;
    final objectsDirectory = await _objectsDirectory();
    await objectsDirectory.create(recursive: true);

    final temporary = File(
      '${objectsDirectory.path}/tmp_obj_${pid}_'
      '${DateTime.now().microsecondsSinceEpoch}_${_tempFileCounter++}',
    );
    final fileSink = temporary.openWrite();
    final compressedSink = ZLibEncoder().startChunkedConversion(fileSink);
    final digestSink = DigestSink();
    final hashSink = hashForAlgorithm(algorithm)
        .startChunkedConversion(digestSink);
    var compressedClosed = false;
    var hashClosed = false;
    var fileClosed = false;
    var bytesWritten = 0;
    final header = ascii.encode('blob $size\x00');

    try {
      hashSink.add(header);
      compressedSink.add(header);
      await for (final chunk in content) {
        if (chunk.length > size - bytesWritten) {
          throw ArgumentError.value(
            size,
            'size',
            'Content stream emitted more than the declared size.',
          );
        }
        bytesWritten += chunk.length;
        hashSink.add(chunk);
        compressedSink.add(chunk);
      }
      if (bytesWritten != size) {
        throw ArgumentError.value(
          size,
          'size',
          'Content stream emitted $bytesWritten bytes.',
        );
      }

      hashSink.close();
      hashClosed = true;
      compressedSink.close();
      compressedClosed = true;
      await fileSink.close();
      fileClosed = true;
      await fileSink.done;

      final id = GitObjectId.parse(
        digestSink.value.toString(),
        algorithm: algorithm,
      );
      final target = File(
        '${objectsDirectory.path}/${id.hex.substring(0, 2)}/'
        '${id.hex.substring(2)}',
      );
      await target.parent.create(recursive: true);
      if (!target.existsSync()) {
        try {
          await temporary.rename(target.path);
        } on FileSystemException {
          if (!target.existsSync()) rethrow;
        }
      }
      return id;
    } finally {
      if (!hashClosed) {
        try {
          hashSink.close();
        } on Object {
          // Best-effort cleanup of the incremental hash sink.
        }
      }
      if (!compressedClosed) {
        try {
          compressedSink.close();
        } on Object {
          // Best-effort cleanup of the zlib sink.
        }
      }
      if (!fileClosed) {
        try {
          await fileSink.close();
        } on Object {
          // Best-effort cleanup of the temporary file handle.
        }
      }
      if (temporary.existsSync()) {
        try {
          await temporary.delete();
        } on FileSystemException {
          // Temporary file may already have been renamed or removed.
        }
      }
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
    final serialized = object.serialize();
    final algorithm = await hashAlgorithm;
    object.validateHashAlgorithm(algorithm);
    final id = GitObjectId.hash(serialized, algorithm: algorithm);
    final objectsDirectory = await _objectsDirectory();
    final file = File(
      '${objectsDirectory.path}/${id.hex.substring(0, 2)}/'
      '${id.hex.substring(2)}',
    );
    await file.parent.create(recursive: true);
    if (file.existsSync()) return id;

    final temporary = File(
      '${file.path}.tmp-$pid-'
      '${DateTime.now().microsecondsSinceEpoch}-${_tempFileCounter++}',
    );
    try {
      await temporary.writeAsBytes(ZLibEncoder().convert(serialized));
      await temporary.rename(file.path);
    } on FileSystemException {
      // A concurrent writer may have installed the same content-addressed file.
      if (!file.existsSync()) rethrow;
    } finally {
      if (temporary.existsSync()) await temporary.delete();
    }
    return id;
  }

  Directory get _worktreeGitDirectory => Directory('${directory.path}/.git');
  Future<Directory?> _resolveGitDirectory() async {
    if (_worktreeGitDirectory.existsSync()) return _worktreeGitDirectory;

    final gitFile = File(_worktreeGitDirectory.path);
    if (gitFile.existsSync()) {
      final content = (await gitFile.readAsString()).trim();
      final match = _gitDirFilePattern.firstMatch(content);
      if (match == null) return null;
      final gitDirPath = match.group(1)!;
      final resolvedPath = isAbsoluteFilePath(gitDirPath)
          ? gitDirPath
          : '${directory.path}${Platform.pathSeparator}$gitDirPath';
      final gitDir = Directory(resolvedPath);
      return gitDir.existsSync() ? gitDir : null;
    }

    final headFile = File('${directory.path}/HEAD');
    final objectsDirectory = await _objectStoreDirectory(directory);
    if (headFile.existsSync() && objectsDirectory.existsSync()) {
      return directory;
    }
    return null;
  }

  Future<Directory> _objectsDirectory() async {
    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory == null) {
      throw GitRepositoryNotFoundException(directory.path);
    }
    return await _objectStoreDirectory(gitDirectory);
  }

  Future<Directory> _commonGitDirectory(Directory gitDirectory) async {
    final commonDirectoryFile = File('${gitDirectory.path}/commondir');
    if (!commonDirectoryFile.existsSync()) return gitDirectory;

    final commonDirectoryPath = (await commonDirectoryFile.readAsString())
        .trim();
    final resolvedPath = isAbsoluteFilePath(commonDirectoryPath)
        ? commonDirectoryPath
        : '${gitDirectory.path}${Platform.pathSeparator}$commonDirectoryPath';
    return Directory(resolvedPath);
  }

  Future<Directory> _objectStoreDirectory(Directory gitDirectory) async {
    final configuredPath =
        objectDirectory?.path ?? Platform.environment['GIT_OBJECT_DIRECTORY'];
    if (configuredPath != null && configuredPath.isNotEmpty) {
      final resolvedPath = isAbsoluteFilePath(configuredPath)
          ? configuredPath
          : '${directory.absolute.path}${Platform.pathSeparator}'
                '$configuredPath';
      return Directory(resolvedPath).absolute;
    }

    final commonDirectory = await _commonGitDirectory(gitDirectory);
    return Directory('${commonDirectory.path}/objects');
  }

  Future<File> _configFile() async {
    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory == null) {
      throw GitRepositoryNotFoundException(directory.path);
    }
    final commonDirectory = await _commonGitDirectory(gitDirectory);
    return File('${commonDirectory.path}/config');
  }

  Future<File> _indexFile() async {
    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory == null) {
      throw GitRepositoryNotFoundException(directory.path);
    }
    return File('${gitDirectory.path}${Platform.pathSeparator}index');
  }

  static GitRemote? _remoteFromConfigContent(String content, String name) {
    final entries = DartGitConfigDocument.getSubsectionEntries(
      content,
      'remote',
    );
    final remoteEntries = entries[name];
    if (remoteEntries == null) return null;
    return buildRemotesFromConfig({name: remoteEntries}).single;
  }

  Future<void> _pruneEmptyDirectories(
    Directory directory, {
    required Directory stopAt,
  }) async {
    var current = directory.absolute;
    final stopPath = stopAt.absolute.path;
    while (current.path != stopPath && current.path.startsWith(stopPath)) {
      if (!current.existsSync()) break;
      if (current.listSync(followLinks: false).isNotEmpty) break;
      await current.delete();
      final parent = current.parent;
      if (parent.path == current.path) break;
      current = parent;
    }
  }

  Future<({GitObjectId? objectId, String? symbolicTarget})?> _readRefValue(
    String name, {
    bool allowHead = false,
  }) async {
    final referenceFile = await _referenceFile(name, allowHead: allowHead);
    if (!referenceFile.existsSync()) return null;
    final content = await referenceFile.readAsString();
    if (!content.startsWith('ref:')) {
      return (
        objectId: _parseLooseRef(name, content, await hashAlgorithm),
        symbolicTarget: null,
      );
    }
    final match = _symbolicRefPattern.firstMatch(content);
    if (match == null) {
      throw GitReferenceFormatException(name, 'Malformed symbolic reference.');
    }
    final target = match.group(1)!;
    _validateRefOrHead(target);
    return (objectId: null, symbolicTarget: target);
  }

  static void _validateRefOrHead(String name) {
    if (name == 'HEAD') return;
    GitReferenceName.validate(name);
  }

  Future<File> _referenceFile(String name, {bool allowHead = false}) async {
    if (allowHead && name == 'HEAD') {
      final gitDirectory = await _resolveGitDirectory();
      if (gitDirectory == null) {
        throw GitRepositoryNotFoundException(directory.path);
      }
      return File('${gitDirectory.path}${Platform.pathSeparator}HEAD');
    }
    GitReferenceName.validate(name);
    final gitDirectory = await _resolveGitDirectory();
    if (gitDirectory == null) {
      throw GitRepositoryNotFoundException(directory.path);
    }
    final commonDirectory = await _commonGitDirectory(gitDirectory);
    final relativePath = name.split('/').join(Platform.pathSeparator);
    return File(
      '${commonDirectory.path}${Platform.pathSeparator}$relativePath',
    );
  }

  static GitObjectId _parseLooseRef(
    String name,
    String content,
    GitHashAlgorithm algorithm,
  ) {
    if (content.startsWith('ref:')) {
      throw UnsupportedGitFormatException(
        'Symbolic reference "$name" is not supported by this operation yet.',
      );
    }
    final pattern = switch (algorithm) {
      GitHashAlgorithm.sha1 => _sha1LooseRefPattern,
      GitHashAlgorithm.sha256 => _sha256LooseRefPattern,
    };
    final match = pattern.firstMatch(content);
    if (match == null) {
      throw GitReferenceFormatException(name, 'Malformed loose reference.');
    }
    return GitObjectId.parse(match.group(1)!, algorithm: algorithm);
  }

  Future<File?> _findLooseObjectFile(
    GitObjectId id,
    Directory objectsDirectory, {
    required Set<String> visitedObjectDirectories,
  }) async {
    final identity = await _objectDirectoryIdentity(objectsDirectory);
    if (!visitedObjectDirectories.add(identity)) return null;
    final file = File(
      '${objectsDirectory.path}/${id.hex.substring(0, 2)}/'
      '${id.hex.substring(2)}',
    );
    if (file.existsSync()) return file;

    for (final alternate in await _alternateObjectDirectories(
      objectsDirectory,
    )) {
      final alternateFile = await _findLooseObjectFile(
        id,
        alternate,
        visitedObjectDirectories: visitedObjectDirectories,
      );
      if (alternateFile != null) return alternateFile;
    }
    return null;
  }

  Stream<List<int>> _streamLooseBlob(File file, GitObjectId id) async* {
    final digestSink = DigestSink();
    final hashSink = hashForAlgorithm(id.algorithm)
        .startChunkedConversion(digestSink);
    var hashClosed = false;
    final headerBytes = <int>[];
    int? expectedSize;
    var contentSize = 0;
    final decompressed = ZLibDecoder()
        .bind(file.openRead())
        .transform(
          StreamTransformer<List<int>, List<int>>.fromHandlers(
            handleError: (error, stackTrace, sink) {
              sink.addError(
                GitObjectFormatException(
                  'Unable to decompress loose object $id.',
                  cause: error,
                  objectId: id,
                ),
                stackTrace,
              );
            },
          ),
        );

    try {
      await for (final chunk in decompressed) {
        hashSink.add(chunk);
        var contentOffset = 0;
        if (expectedSize == null) {
          final separator = chunk.indexOf(0);
          if (separator < 0) {
            headerBytes.addAll(chunk);
            if (headerBytes.length > 128) {
              throw GitObjectFormatException(
                'Invalid loose object header for $id.',
                objectId: id,
              );
            }
            continue;
          }
          headerBytes.addAll(chunk.sublist(0, separator));
          late final String header;
          try {
            header = ascii.decode(headerBytes);
          } on FormatException catch (error) {
            throw GitObjectFormatException(
              'Invalid loose object header for $id.',
              cause: error,
              objectId: id,
            );
          }
          final match = _looseBlobHeaderPattern.firstMatch(header);
          if (match == null) {
            throw GitObjectFormatException(
              'Object $id is not a blob or has an invalid header.',
              objectId: id,
            );
          }
          expectedSize = int.tryParse(match.group(1)!);
          if (expectedSize == null) {
            throw GitObjectFormatException(
              'Invalid loose object size for $id.',
              objectId: id,
            );
          }
          contentOffset = separator + 1;
        }

        final content = chunk.sublist(contentOffset);
        if (content.length > expectedSize - contentSize) {
          throw GitObjectFormatException(
            'Loose object size does not match $id.',
            objectId: id,
          );
        }
        contentSize += content.length;
        if (content.isNotEmpty) yield content;
      }

      hashSink.close();
      hashClosed = true;
      if (expectedSize == null || contentSize != expectedSize) {
        throw GitObjectFormatException(
          'Loose object size does not match $id.',
          objectId: id,
        );
      }
      if (digestSink.value.toString() != id.hex) {
        throw GitObjectFormatException(
          'Loose object hash does not match $id.',
          objectId: id,
        );
      }
    } finally {
      if (!hashClosed) hashSink.close();
    }
  }

  Future<GitStoredObject?> _readObject(
    GitObjectId id,
    Directory objectsDirectory, {
    required Set<String> excludedPackPaths,
    required Set<String> visitedObjectDirectories,
    required Set<GitObjectId> activeDeltaBaseIds,
    bool isDeltaBase = false,
  }) async {
    final objectDirectoryIdentity = await _objectDirectoryIdentity(
      objectsDirectory,
    );
    if (!visitedObjectDirectories.add(objectDirectoryIdentity)) return null;
    if (isDeltaBase && !activeDeltaBaseIds.add(id)) {
      throw GitObjectFormatException(
        'Packed object delta chain contains a cycle at $id.',
        objectId: id,
      );
    }

    try {
      return await _readObjectInDirectory(
        id,
        objectsDirectory,
        excludedPackPaths: excludedPackPaths,
        visitedObjectDirectories: visitedObjectDirectories,
        activeDeltaBaseIds: activeDeltaBaseIds,
      );
    } finally {
      if (isDeltaBase) activeDeltaBaseIds.remove(id);
    }
  }

  Future<GitStoredObject?> _readObjectInDirectory(
    GitObjectId id,
    Directory objectsDirectory, {
    required Set<String> excludedPackPaths,
    required Set<String> visitedObjectDirectories,
    required Set<GitObjectId> activeDeltaBaseIds,
  }) async {
    final looseFile = File(
      '${objectsDirectory.path}/${id.hex.substring(0, 2)}/'
      '${id.hex.substring(2)}',
    );
    if (looseFile.existsSync()) {
      late final Uint8List serialized;
      try {
        serialized = Uint8List.fromList(
          ZLibDecoder().convert(await looseFile.readAsBytes()),
        );
      } on Object catch (error) {
        throw GitObjectFormatException(
          'Unable to decompress loose object $id.',
          cause: error,
          objectId: id,
        );
      }
      final separator = serialized.indexOf(0);
      if (separator < 0) {
        throw GitObjectFormatException(
          'Invalid loose object header for $id.',
          objectId: id,
        );
      }

      late final String header;
      try {
        header = ascii.decode(Uint8List.sublistView(serialized, 0, separator));
      } on FormatException catch (error) {
        throw GitObjectFormatException(
          'Invalid loose object header for $id.',
          cause: error,
          objectId: id,
        );
      }
      final match = _looseObjectHeaderPattern.firstMatch(header);
      if (match == null) {
        throw GitObjectFormatException(
          'Invalid loose object header for $id.',
          objectId: id,
        );
      }
      final type = _parseType(match.group(1)!);
      final content = serialized.sublist(separator + 1);
      final declaredSize = int.tryParse(match.group(2)!);
      if (declaredSize == null || content.length != declaredSize) {
        throw GitObjectFormatException(
          'Invalid loose object size for $id.',
          objectId: id,
        );
      }
      if (GitObjectId.hash(serialized, algorithm: id.algorithm) != id) {
        throw GitObjectFormatException(
          'Loose object hash does not match $id.',
          objectId: id,
        );
      }

      return GitStoredObject(id: id, type: type, content: content);
    }

    final packDirectory = Directory('${objectsDirectory.path}/pack');
    final indexFiles = packDirectory.existsSync()
        ? (packDirectory
              .listSync(followLinks: false)
              .whereType<File>()
              .where((file) => file.path.endsWith('.idx'))
              .toList()
            ..sort((left, right) => left.path.compareTo(right.path)))
        : <File>[];

    for (final indexFile in indexFiles) {
      final packFile = File(
        '${indexFile.path.substring(0, indexFile.path.length - 4)}.pack',
      );
      if (excludedPackPaths.contains(packFile.path)) continue;
      final packIndex = GitPackIndex.decode(
        await indexFile.readAsBytes(),
        algorithm: id.algorithm,
      );
      if (!packIndex.contains(id)) continue;
      if (!packFile.existsSync()) {
        throw GitObjectFormatException(
          'Pack index has no matching packfile: ${packFile.path}.',
          objectId: id,
        );
      }
      final nestedExcluded = {...excludedPackPaths, packFile.path};
      return await GitPackFile(file: packFile, index: packIndex).readObject(
        id,
        readExternal: (baseId) => _readObject(
          baseId,
          objectsDirectory,
          excludedPackPaths: nestedExcluded,
          visitedObjectDirectories: <String>{},
          activeDeltaBaseIds: activeDeltaBaseIds,
          isDeltaBase: true,
        ),
      );
    }

    for (final alternate in await _alternateObjectDirectories(
      objectsDirectory,
    )) {
      final object = await _readObject(
        id,
        alternate,
        excludedPackPaths: excludedPackPaths,
        visitedObjectDirectories: visitedObjectDirectories,
        activeDeltaBaseIds: activeDeltaBaseIds,
      );
      if (object != null) return object;
    }
    return null;
  }

  Future<List<Directory>> _alternateObjectDirectories(
    Directory objectsDirectory,
  ) async {
    final alternatesFile = File('${objectsDirectory.path}/info/alternates');
    if (!alternatesFile.existsSync()) return [];

    late final List<String> paths;
    try {
      paths = await alternatesFile.readAsLines();
    } on Object catch (error) {
      throw GitObjectFormatException(
        'Unable to read alternate object database list.',
        cause: error,
      );
    }

    final alternates = <Directory>[];
    for (var path in paths) {
      if (path.endsWith('\r')) path = path.substring(0, path.length - 1);
      if (path.isEmpty) continue;
      if (path.contains('\x00')) {
        throw const GitObjectFormatException(
          'Alternate object directory path contains a NUL byte.',
        );
      }
      final resolvedPath = isAbsoluteFilePath(path)
          ? path
          : '${objectsDirectory.path}${Platform.pathSeparator}$path';
      final alternate = Directory(resolvedPath).absolute;
      if (!alternate.existsSync()) {
        throw GitObjectFormatException(
          'Alternate object directory does not exist: ${alternate.path}.',
        );
      }
      alternates.add(alternate);
    }
    return alternates;
  }

  Future<String> _objectDirectoryIdentity(Directory objectsDirectory) async {
    try {
      return await objectsDirectory.resolveSymbolicLinks();
    } on FileSystemException {
      return objectsDirectory.absolute.path;
    }
  }

  static GitObjectType _parseType(String value) =>
      GitObjectType.values.firstWhere((type) => type.name == value);
  static void _requireAlgorithm(GitObjectId id, GitHashAlgorithm algorithm) {
    if (id.algorithm != algorithm) {
      throw UnsupportedGitFormatException(
        'Object ID uses ${id.algorithm.gitName}, but repository uses '
        '${algorithm.gitName}.',
      );
    }
  }
}
