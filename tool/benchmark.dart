import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_git/dart_git.dart';

const _usage = '''
Usage: dart run tool/benchmark.dart [options]

Options:
  --backend=dart|native   Repository backend to measure (default: dart)
  --objects=COUNT         Unique blobs to write and read (default: 1000)
  --payload-bytes=COUNT   Payload bytes per blob (default: 1024)
  --commits=COUNT         Linear history length to traverse (default: 1000)
  --help                  Show this message
''';

Future<void> main(List<String> arguments) async {
  if (arguments.contains('--help')) {
    stdout.write(_usage);
    return;
  }

  late final _BenchmarkOptions options;
  try {
    options = _BenchmarkOptions.parse(arguments);
  } on FormatException catch (error) {
    stderr
      ..writeln(error.message)
      ..write(_usage);
    exitCode = 64;
    return;
  }

  final backendName = options.backend == GitBackendType.dart
      ? 'pure Dart'
      : 'native Git';
  stdout
    ..writeln('dart_git benchmark')
    ..writeln('Backend: $backendName')
    ..writeln(
      'Blobs: ${options.objects} x ${options.payloadBytes} payload bytes',
    )
    ..writeln('Commits: ${options.commits}')
    ..writeln(
      'Timings exclude fixture construction and use warm object caches.',
    )
    ..writeln();

  final directory = await Directory.systemTemp.createTemp(
    'dart_git_benchmark_',
  );
  try {
    final repository = await GitRepository.init(
      directory,
      backend: options.backend,
    );
    final objects = List<GitBlob>.generate(
      options.objects,
      (index) => _makeBlob(index, options.payloadBytes),
    );
    final objectIds = <GitObjectId>[];

    final writeTimer = Stopwatch()..start();
    for (final object in objects) {
      objectIds.add(await repository.writeObject(object));
    }
    writeTimer.stop();
    _report('Blob writes', writeTimer, options.objects);

    final readTimer = Stopwatch()..start();
    for (final id in objectIds) {
      final stored = await repository.readObject(id);
      if (stored == null || stored.type != GitObjectType.blob) {
        throw StateError('Unable to read benchmark blob $id.');
      }
    }
    readTimer.stop();
    _report('Blob reads (warm)', readTimer, options.objects);

    final treeId = await repository.writeObject(GitTree(entries: const []));
    final signature = GitSignature(
      name: 'dart_git benchmark',
      email: 'benchmark@example.invalid',
      timestamp: DateTime.utc(2024),
      timezone: '+0000',
    );
    GitObjectId? parentId;
    for (var index = 0; index < options.commits; index++) {
      final commit = GitCommit(
        treeId: treeId,
        parentIds: parentId == null ? const [] : [parentId],
        author: signature,
        committer: signature,
        message: 'benchmark commit $index\n',
      );
      parentId = await repository.writeObject(commit);
    }

    final traversalTimer = Stopwatch()..start();
    final history = await repository.walkHistory(start: parentId);
    traversalTimer.stop();
    if (history.length != options.commits) {
      throw StateError(
        'Expected ${options.commits} commits, traversed ${history.length}.',
      );
    }
    _report('History traversal (warm)', traversalTimer, history.length);
  } finally {
    if (directory.existsSync()) await directory.delete(recursive: true);
  }
}

GitBlob _makeBlob(int objectIndex, int payloadBytes) {
  final prefix = utf8.encode('benchmark object $objectIndex\n');
  final content = Uint8List(prefix.length + payloadBytes)
    ..setRange(0, prefix.length, prefix);
  for (var index = prefix.length; index < content.length; index++) {
    content[index] = (index + objectIndex) & 0xff;
  }
  return GitBlob(content);
}

void _report(String label, Stopwatch timer, int count) {
  final seconds = timer.elapsedMicroseconds / Duration.microsecondsPerSecond;
  final rate = count / (seconds == 0 ? 0.000001 : seconds);
  stdout.writeln(
    '$label: ${seconds.toStringAsFixed(3)} s, '
    '${rate.toStringAsFixed(1)} objects/s',
  );
}

final class _BenchmarkOptions {
  const new({
    required this.backend,
    required this.objects,
    required this.payloadBytes,
    required this.commits,
  });

  factory parse(List<String> arguments) {
    var backend = 'dart';
    var objects = 1000;
    var payloadBytes = 1024;
    var commits = 1000;

    for (final argument in arguments) {
      final separator = argument.indexOf('=');
      if (separator < 0) {
        throw FormatException('Invalid option: $argument');
      }
      final name = argument.substring(0, separator);
      final value = argument.substring(separator + 1);
      switch (name) {
        case '--backend':
          backend = value;
        case '--objects':
          objects = _parseInt(name, value);
        case '--payload-bytes':
          payloadBytes = _parseInt(name, value);
        case '--commits':
          commits = _parseInt(name, value);
        default:
          throw FormatException('Unknown option: $name');
      }
    }

    if (backend != 'dart' && backend != 'native') {
      throw FormatException('Unsupported backend: $backend');
    }
    if (objects < 1 || commits < 1 || payloadBytes < 0) {
      throw const FormatException(
        'Objects and commits must be positive; '
        'payload bytes cannot be negative.',
      );
    }

    return _BenchmarkOptions(
      backend: backend == 'dart' ? GitBackendType.dart : GitBackendType.native,
      objects: objects,
      payloadBytes: payloadBytes,
      commits: commits,
    );
  }

  final GitBackendType backend;
  final int objects;
  final int payloadBytes;
  final int commits;
}

int _parseInt(String name, String value) {
  final parsed = int.tryParse(value);
  if (parsed == null) {
    throw FormatException('Invalid value for $name: $value');
  }
  return parsed;
}
