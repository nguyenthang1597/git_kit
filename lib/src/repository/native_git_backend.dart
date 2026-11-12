import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/git_config.dart';
import 'package:dart_git/src/repository/git_exception.dart';

/// Git object storage delegated to the installed `git` executable.
class NativeGitBackend implements GitBackend {
  new({required this.directory});

  final Directory directory;

  @override
  Future<void> initialize() async {
    await directory.create(recursive: true);
    await _runGit(['init', '--quiet']);
  }

  @override
  Future<bool> get isRepository async {
    if (!directory.existsSync()) return false;
    final result = await _runGit([
      'rev-parse',
      '--git-dir',
    ], checkExitCode: false);
    return result.exitCode == 0;
  }

  @override
  Future<String?> getConfig(String key) async {
    final parsedKey = GitConfigKey.parse(key);
    final result = await _runGit([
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
  Future<void> setConfig(String key, String value) async {
    if (value.contains('\x00')) {
      throw ArgumentError.value(value, 'value', 'Cannot contain NUL');
    }
    final parsedKey = GitConfigKey.parse(key);
    await _runGit([
      'config',
      '--local',
      '--replace-all',
      parsedKey.canonicalName,
      value,
    ]);
  }

  @override
  Future<GitStoredObject?> readObject(GitObjectId id) async {
    _requireSha1(id);
    final result = await _runGit(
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
    final serialized = <int>[
      ...ascii.encode('${type.name} $size\x00'),
      ...content,
    ];
    if (GitObjectId.hash(serialized) != id) {
      throw GitObjectFormatException(
        'Object hash does not match $id.',
        objectId: id,
      );
    }
    return GitStoredObject(id: id, type: type, content: content);
  }

  @override
  Future<GitObjectId> writeObject(GitObject object) async {
    final result = await _runGit([
      'hash-object',
      '-w',
      '-t',
      object.type.name,
      '--stdin',
    ], input: object.encode());
    final output = result.stdout is String
        ? result.stdout as String
        : ascii.decode(_bytes(result.stdout));
    final id = GitObjectId.parse(output.trim());
    if (id != object.id) {
      throw GitObjectFormatException(
        'Git returned an unexpected object ID: $id',
        objectId: id,
      );
    }
    return id;
  }

  Future<ProcessResult> _runGit(
    List<String> arguments, {
    List<int>? input,
    bool binaryOutput = false,
    bool checkExitCode = true,
  }) async {
    late final Process process;
    try {
      process = await Process.start(
        'git',
        arguments,
        workingDirectory: directory.path,
      );
    } on ProcessException catch (error) {
      throw GitProcessException(
        arguments: arguments,
        exitCode: error.errorCode,
        stderr: '',
        cause: error,
      );
    }
    final stdoutFuture = process.stdout.expand((chunk) => chunk).toList();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    if (input != null) process.stdin.add(input);
    await process.stdin.close();

    final stdoutBytes = await stdoutFuture;
    final stderr = await stderrFuture;
    final exitCode = await process.exitCode;
    final result = ProcessResult(
      process.pid,
      exitCode,
      binaryOutput ? Uint8List.fromList(stdoutBytes) : utf8.decode(stdoutBytes),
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

  static void _requireSha1(GitObjectId id) {
    if (id.algorithm != GitHashAlgorithm.sha1) {
      throw const UnsupportedGitFormatException(
        'Only SHA-1 repositories are currently supported.',
      );
    }
  }
}
