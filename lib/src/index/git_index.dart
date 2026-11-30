import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_git/src/core/git_file_mode.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/index/git_index_entry.dart';
import 'package:dart_git/src/index/git_index_extension.dart';
import 'package:dart_git/src/repository/git_exception.dart';
import 'package:meta/meta.dart';

/// The Git index file, including its version, entries, and extensions.
@immutable
class GitIndex {
  new({
    this.version = 2,
    this.hashAlgorithm = GitHashAlgorithm.sha1,
    List<GitIndexEntry> entries = const [],
    List<GitIndexExtension> extensions = const [],
  }) : entries = List.unmodifiable(_sortedEntries(entries)),
       extensions = List.unmodifiable(extensions) {
    if (version < 2 || version > 4) {
      throw UnsupportedGitFormatException(
        'Git index version $version is not supported.',
      );
    }
    _validateEntries(this.entries, version, hashAlgorithm);
    _validateExtensions(this.extensions);
  }

  /// Decodes and validates a complete index file, including its hash trailer.
  factory decode(
    List<int> contents, {
    GitHashAlgorithm algorithm = GitHashAlgorithm.sha1,
  }) {
    final hashLength = _hashByteLength(algorithm);
    if (contents.length < 12 + hashLength) {
      throw const GitIndexFormatException('Git index is truncated.');
    }
    final bytes = Uint8List.fromList(contents);
    final checksumOffset = bytes.length - hashLength;
    final expectedChecksum = GitObjectId.hash(
      bytes.sublist(0, checksumOffset),
      algorithm: algorithm,
    );
    final actualChecksum = _idFromBytes(
      bytes.sublist(checksumOffset),
      algorithm,
    );
    if (actualChecksum != expectedChecksum) {
      throw const GitIndexFormatException('Git index checksum does not match.');
    }

    final reader = _IndexReader(bytes, checksumOffset);
    if (_decodeAscii(reader.readBytes(4), 'index signature') != 'DIRC') {
      throw const GitIndexFormatException('Invalid Git index signature.');
    }
    final version = reader.readUint32();
    if (version < 2 || version > 4) {
      throw UnsupportedGitFormatException(
        'Git index version $version is not supported.',
      );
    }
    final entryCount = reader.readUint32();
    if (entryCount > reader.remaining ~/ 63) {
      throw const GitIndexFormatException('Git index entry count is invalid.');
    }

    final entries = <GitIndexEntry>[];
    var previousPath = <int>[];
    for (var index = 0; index < entryCount; index++) {
      final entryStart = reader.offset;
      final ctimeSeconds = reader.readUint32();
      final ctimeNanoseconds = reader.readUint32();
      final mtimeSeconds = reader.readUint32();
      final mtimeNanoseconds = reader.readUint32();
      final device = reader.readUint32();
      final inode = reader.readUint32();
      final modeValue = reader.readUint32();
      final uid = reader.readUint32();
      final gid = reader.readUint32();
      final size = reader.readUint32();
      final objectId = _idFromBytes(reader.readBytes(hashLength), algorithm);
      final flags = reader.readUint16();
      final hasExtendedFlags = flags & 0x4000 != 0;
      if (hasExtendedFlags && version == 2) {
        throw const GitIndexFormatException(
          'Version 2 index entry has extended flags.',
        );
      }
      final extendedFlags = hasExtendedFlags ? reader.readUint16() : 0;

      late final List<int> pathBytes;
      if (version == 4) {
        final stripLength = reader.readVarint();
        if (stripLength > previousPath.length) {
          throw const GitIndexFormatException(
            'Version 4 index path prefix is invalid.',
          );
        }
        pathBytes = [
          ...previousPath.take(previousPath.length - stripLength),
          ...reader.readNulTerminatedBytes(),
        ];
      } else {
        pathBytes = reader.readNulTerminatedBytes();
      }
      final declaredPathLength = flags & 0x0fff;
      if (declaredPathLength !=
          (pathBytes.length > 0x0fff ? 0x0fff : pathBytes.length)) {
        throw const GitIndexFormatException(
          'Index entry path length flag does not match its path.',
        );
      }
      previousPath = pathBytes;

      if (version != 4) {
        final entryLength = reader.offset - entryStart;
        final paddingLength = (8 - entryLength % 8) % 8;
        for (final byte in reader.readBytes(paddingLength)) {
          if (byte != 0) {
            throw const GitIndexFormatException(
              'Index entry padding is not zero-filled.',
            );
          }
        }
      }

      final mode = _decodeMode(modeValue);
      if (mode == GitFileMode.directory) {
        throw const GitIndexFormatException(
          'Index entries cannot represent trees.',
        );
      }
      final path = _decodePath(pathBytes);
      entries.add(
        GitIndexEntry(
          path: path,
          mode: mode,
          objectId: objectId,
          ctimeSeconds: ctimeSeconds,
          ctimeNanoseconds: ctimeNanoseconds,
          mtimeSeconds: mtimeSeconds,
          mtimeNanoseconds: mtimeNanoseconds,
          device: device,
          inode: inode,
          uid: uid,
          gid: gid,
          size: size,
          stage: (flags >> 12) & 0x3,
          assumeValid: flags & 0x8000 != 0,
          extendedFlags: extendedFlags,
          hasExtendedFlags: hasExtendedFlags,
        ),
      );
    }

    _validateEntryOrder(entries);
    final extensions = <GitIndexExtension>[];
    while (reader.remaining > 0) {
      if (reader.remaining < 8) {
        throw const GitIndexFormatException('Truncated Git index extension.');
      }
      final signature = _decodeAscii(
        reader.readBytes(4),
        'extension signature',
      );
      final length = reader.readUint32();
      if (length > reader.remaining) {
        throw const GitIndexFormatException('Truncated Git index extension.');
      }
      if (!RegExp(r'^[A-Za-z]{4}$').hasMatch(signature)) {
        throw const GitIndexFormatException(
          'Invalid Git index extension signature.',
        );
      }
      if (_isMandatoryExtension(signature)) {
        throw UnsupportedGitFormatException(
          'Required Git index extension "$signature" is not supported.',
        );
      }
      extensions.add(
        GitIndexExtension(signature: signature, data: reader.readBytes(length)),
      );
    }
    return GitIndex(
      version: version,
      hashAlgorithm: algorithm,
      entries: entries,
      extensions: extensions,
    );
  }

  final List<GitIndexEntry> entries;
  final List<GitIndexExtension> extensions;
  final GitHashAlgorithm hashAlgorithm;
  final int version;

  /// Encodes the index and appends its checksum.
  Uint8List encode() {
    final output = <int>[
      ...ascii.encode('DIRC'),
      ..._uint32Bytes(version),
      ..._uint32Bytes(entries.length),
    ];
    var previousPath = <int>[];
    for (final entry in entries) {
      final pathBytes = utf8.encode(entry.path);
      final hasExtendedFlags =
          entry.hasExtendedFlags || entry.extendedFlags != 0;
      if (hasExtendedFlags && version == 2) {
        throw const GitIndexFormatException(
          'Version 2 index cannot store extended flags.',
        );
      }
      final entryStart = output.length;
      for (final value in [
        entry.ctimeSeconds,
        entry.ctimeNanoseconds,
        entry.mtimeSeconds,
        entry.mtimeNanoseconds,
        entry.device,
        entry.inode,
        int.parse(entry.mode.value, radix: 8),
        entry.uid,
        entry.gid,
        entry.size,
      ]) {
        output.addAll(_uint32Bytes(value));
      }
      if (entry.objectId.algorithm != hashAlgorithm) {
        throw UnsupportedGitFormatException(
          'Index object IDs must use $hashAlgorithm.',
        );
      }
      output.addAll(entry.objectId.toBytes());
      final nameLength = pathBytes.length > 0x0fff ? 0x0fff : pathBytes.length;
      final flags =
          (entry.assumeValid ? 0x8000 : 0) |
          (hasExtendedFlags ? 0x4000 : 0) |
          (entry.stage << 12) |
          nameLength;
      output.addAll(_uint16Bytes(flags));
      if (hasExtendedFlags) output.addAll(_uint16Bytes(entry.extendedFlags));

      if (version == 4) {
        final commonLength = _commonPrefixLength(previousPath, pathBytes);
        output
          ..addAll(_encodeVarint(previousPath.length - commonLength))
          ..addAll(pathBytes.skip(commonLength))
          ..add(0);
      } else {
        output
          ..addAll(pathBytes)
          ..add(0);
        while ((output.length - entryStart) % 8 != 0) {
          output.add(0);
        }
      }
      previousPath = pathBytes;
    }

    for (final extension in extensions) {
      output
        ..addAll(ascii.encode(extension.signature))
        ..addAll(_uint32Bytes(extension.data.length))
        ..addAll(extension.data);
    }
    output.addAll(GitObjectId.hash(output, algorithm: hashAlgorithm).toBytes());
    return Uint8List.fromList(output);
  }

  static List<GitIndexEntry> _sortedEntries(List<GitIndexEntry> entries) {
    final sorted = [...entries]..sort(_compareEntries);
    return sorted;
  }

  static void _validateEntries(
    List<GitIndexEntry> entries,
    int version,
    GitHashAlgorithm hashAlgorithm,
  ) {
    final seen = <String>{};
    for (final entry in entries) {
      _validatePath(entry.path);
      if (entry.mode == GitFileMode.directory) {
        throw ArgumentError.value(
          entry.mode,
          'mode',
          'Index entries cannot represent trees.',
        );
      }
      if (entry.objectId.algorithm != hashAlgorithm) {
        throw UnsupportedGitFormatException(
          'Index object IDs must use $hashAlgorithm.',
        );
      }
      if (entry.stage < 0 || entry.stage > 3) {
        throw ArgumentError.value(entry.stage, 'stage');
      }
      if (entry.extendedFlags < 0 || entry.extendedFlags > 0xffff) {
        throw ArgumentError.value(entry.extendedFlags, 'extendedFlags');
      }
      if (version == 2 &&
          (entry.hasExtendedFlags || entry.extendedFlags != 0)) {
        throw const GitIndexFormatException(
          'Version 2 index cannot store extended flags.',
        );
      }
      [
        entry.ctimeSeconds,
        entry.ctimeNanoseconds,
        entry.mtimeSeconds,
        entry.mtimeNanoseconds,
        entry.device,
        entry.inode,
        entry.uid,
        entry.gid,
        entry.size,
      ].forEach(_validateUint32);
      final identity = '${entry.path}\x00${entry.stage}';
      if (!seen.add(identity)) {
        throw ArgumentError.value(
          entry.path,
          'entries',
          'Duplicate path and stage in index.',
        );
      }
    }
  }

  static void _validateExtensions(List<GitIndexExtension> extensions) {
    for (final extension in extensions) {
      if (!RegExp(r'^[A-Za-z]{4}$').hasMatch(extension.signature)) {
        throw ArgumentError.value(extension.signature, 'signature');
      }
      if (_isMandatoryExtension(extension.signature)) {
        throw UnsupportedGitFormatException(
          'Required Git index extension "${extension.signature}" '
          'is not supported.',
        );
      }
      _validateUint32(extension.data.length);
    }
  }

  static void _validatePath(String path) {
    if (!_isValidPath(path)) {
      throw ArgumentError.value(path, 'path', 'Invalid Git index path.');
    }
  }

  static bool _isValidPath(String path) =>
      path.isNotEmpty &&
      !path.startsWith('/') &&
      !path.contains('\x00') &&
      !path
          .split('/')
          .any(
            (component) =>
                component.isEmpty || component == '.' || component == '..',
          );

  static void _validateEntryOrder(List<GitIndexEntry> entries) {
    for (var index = 1; index < entries.length; index++) {
      if (_compareEntries(entries[index - 1], entries[index]) >= 0) {
        throw const GitIndexFormatException(
          'Git index entries are not sorted or contain duplicates.',
        );
      }
    }
  }

  static int _compareEntries(GitIndexEntry left, GitIndexEntry right) {
    final leftBytes = utf8.encode(left.path);
    final rightBytes = utf8.encode(right.path);
    final length = leftBytes.length < rightBytes.length
        ? leftBytes.length
        : rightBytes.length;
    for (var index = 0; index < length; index++) {
      final comparison = leftBytes[index].compareTo(rightBytes[index]);
      if (comparison != 0) return comparison;
    }
    final pathComparison = leftBytes.length.compareTo(rightBytes.length);
    return pathComparison != 0
        ? pathComparison
        : left.stage.compareTo(right.stage);
  }

  static int _commonPrefixLength(List<int> left, List<int> right) {
    final length = left.length < right.length ? left.length : right.length;
    var index = 0;
    while (index < length && left[index] == right[index]) {
      index++;
    }
    return index;
  }

  static List<int> _encodeVarint(int value) {
    final bytes = <int>[value & 0x7f];
    var remaining = value;
    while (remaining > 0x7f) {
      remaining = (remaining >> 7) - 1;
      bytes.add((remaining & 0x7f) | 0x80);
    }
    return bytes.reversed.toList(growable: false);
  }

  static GitFileMode _decodeMode(int value) {
    try {
      return GitFileMode.fromValue(value.toRadixString(8));
    } on FormatException catch (error) {
      throw GitIndexFormatException('Unsupported index entry mode: $error');
    }
  }

  static String _decodePath(List<int> bytes) {
    late final String path;
    try {
      path = utf8.decode(bytes);
    } on FormatException catch (error) {
      throw GitIndexFormatException('Index path is not valid UTF-8: $error');
    }
    if (!_isValidPath(path)) {
      throw const GitIndexFormatException('Invalid Git index path.');
    }
    return path;
  }

  static String _decodeAscii(List<int> bytes, String field) {
    try {
      return ascii.decode(bytes);
    } on FormatException catch (error) {
      throw GitIndexFormatException('Invalid $field: $error');
    }
  }

  static GitObjectId _idFromBytes(List<int> bytes, GitHashAlgorithm algorithm) {
    if (bytes.length != _hashByteLength(algorithm)) {
      throw GitIndexFormatException('Invalid $algorithm object ID length.');
    }
    return GitObjectId.parse(
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
      algorithm: algorithm,
    );
  }

  static int _hashByteLength(GitHashAlgorithm algorithm) => switch (algorithm) {
    GitHashAlgorithm.sha1 => 20,
    GitHashAlgorithm.sha256 => 32,
  };

  static bool _isMandatoryExtension(String signature) {
    final first = signature.codeUnitAt(0);
    return first >= 0x61 && first <= 0x7a;
  }

  static void _validateUint32(int value) {
    if (value < 0 || value > 0xffffffff) {
      throw ArgumentError.value(
        value,
        'value',
        'Must be an unsigned 32-bit integer.',
      );
    }
  }

  static List<int> _uint16Bytes(int value) {
    if (value < 0 || value > 0xffff) {
      throw ArgumentError.value(
        value,
        'value',
        'Must be an unsigned 16-bit integer.',
      );
    }
    return [value >> 8, value & 0xff];
  }

  static List<int> _uint32Bytes(int value) {
    _validateUint32(value);
    return [
      (value >> 24) & 0xff,
      (value >> 16) & 0xff,
      (value >> 8) & 0xff,
      value & 0xff,
    ];
  }
}

/// Atomically replaces [file] using Git's `index.lock` convention.
Future<void> writeGitIndexFile(File file, GitIndex index) async {
  final contents = index.encode();
  await file.parent.create(recursive: true);
  final lockFile = File('${file.path}.lock');
  try {
    await lockFile.create(exclusive: true);
  } on FileSystemException catch (error) {
    throw GitIndexLockException(
      file.path,
      'Unable to acquire the index lock: ${error.message}',
    );
  }

  try {
    await lockFile.writeAsBytes(contents, flush: true);
    await lockFile.rename(file.path);
  } finally {
    if (lockFile.existsSync()) await lockFile.delete();
  }
}

class _IndexReader {
  new(this.bytes, this.limit);

  final Uint8List bytes;
  final int limit;
  int offset = 0;

  int get remaining => limit - offset;

  List<int> readBytes(int length) {
    if (length < 0 || length > remaining) {
      throw const GitIndexFormatException('Git index is truncated.');
    }
    final result = bytes.sublist(offset, offset + length);
    offset += length;
    return result;
  }

  List<int> readNulTerminatedBytes() {
    final end = bytes.indexOf(0, offset);
    if (end < 0 || end >= limit) {
      throw const GitIndexFormatException(
        'Git index path is missing its NUL terminator.',
      );
    }
    final result = bytes.sublist(offset, end);
    offset = end + 1;
    return result;
  }

  int readUint16() {
    if (remaining < 2) {
      throw const GitIndexFormatException('Git index is truncated.');
    }
    final value = ByteData.sublistView(bytes).getUint16(offset);
    offset += 2;
    return value;
  }

  int readUint32() {
    if (remaining < 4) {
      throw const GitIndexFormatException('Git index is truncated.');
    }
    final value = ByteData.sublistView(bytes).getUint32(offset);
    offset += 4;
    return value;
  }

  int readVarint() {
    var byte = readBytes(1).single;
    var value = byte & 0x7f;
    while (byte & 0x80 != 0) {
      value++;
      byte = readBytes(1).single;
      value = (value << 7) | (byte & 0x7f);
    }
    return value;
  }
}
