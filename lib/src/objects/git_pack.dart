import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dart_git/src/core/git_object_id.dart';
import 'package:dart_git/src/objects/git_object_type.dart';
import 'package:dart_git/src/repository/git_backend.dart';
import 'package:dart_git/src/repository/git_exception.dart';

/// Reader for the pack index v2 format used by modern Git repositories.
final class GitPackIndex {
  new _({
    required this.algorithm,
    required this.packChecksum,
    required this.objectIds,
    required this.offsets,
    required this.crc32Values,
    required this.idByOffset,
  });

  factory decode(
    List<int> contents, {
    GitHashAlgorithm algorithm = GitHashAlgorithm.sha1,
  }) {
    final digestLength = _digestLength(algorithm);
    final bytes = Uint8List.fromList(contents);
    if (bytes.length < 8 + 256 * 4 + digestLength * 2) {
      throw const GitObjectFormatException('Pack index is truncated.');
    }

    final expectedIndexChecksum = bytes.sublist(bytes.length - digestLength);
    final actualIndexChecksum = _hashBytes(
      bytes.sublist(0, bytes.length - digestLength),
      algorithm,
    );
    if (!_bytesEqual(expectedIndexChecksum, actualIndexChecksum)) {
      throw const GitObjectFormatException('Pack index checksum is invalid.');
    }

    if (_uint32(bytes, 0) != 0xff744f63) {
      throw const UnsupportedGitFormatException(
        'Only Git pack index version 2 is supported.',
      );
    }
    if (_uint32(bytes, 4) != 2) {
      throw const UnsupportedGitFormatException(
        'Only Git pack index version 2 is supported.',
      );
    }

    var previousFanout = 0;
    final fanout = List<int>.generate(256, (index) {
      final value = _uint32(bytes, 8 + index * 4);
      if (value < previousFanout) {
        throw const GitObjectFormatException(
          'Pack index fanout table is not monotonic.',
        );
      }
      previousFanout = value;
      return value;
    });
    final objectCount = fanout.last;
    const namesOffset = 8 + 256 * 4;
    final crcOffset = namesOffset + objectCount * digestLength;
    final offsetsOffset = crcOffset + objectCount * 4;
    if (crcOffset < namesOffset ||
        offsetsOffset < crcOffset ||
        offsetsOffset > bytes.length - digestLength * 2) {
      throw const GitObjectFormatException(
        'Pack index tables exceed the file length.',
      );
    }

    final objectIds = <GitObjectId>[];
    final crc32Values = <int>[];
    final smallOffsets = <int>[];
    final largeOffsetReferences = <int>[];
    var largeOffsetCount = 0;
    var previousId = '';
    final seenByFirstByte = List<int>.filled(256, 0);

    for (var index = 0; index < objectCount; index++) {
      final nameStart = namesOffset + index * digestLength;
      final hex = _toHex(bytes, nameStart, digestLength);
      if (index > 0 && hex.compareTo(previousId) <= 0) {
        throw const GitObjectFormatException(
          'Pack index object IDs are not strictly sorted.',
        );
      }
      previousId = hex;
      final id = GitObjectId.parse(hex, algorithm: algorithm);
      objectIds.add(id);
      seenByFirstByte[bytes[nameStart]]++;
      crc32Values.add(_uint32(bytes, crcOffset + index * 4));

      final packedOffset = _uint32(bytes, offsetsOffset + index * 4);
      if (packedOffset & 0x80000000 != 0) {
        final largeIndex = packedOffset & 0x7fffffff;
        if (largeIndex >= objectCount) {
          throw const GitObjectFormatException(
            'Pack index references a missing 64-bit offset.',
          );
        }
        if (largeIndex + 1 > largeOffsetCount) {
          largeOffsetCount = largeIndex + 1;
        }
        largeOffsetReferences.add(largeIndex);
        smallOffsets.add(-1);
      } else {
        if (packedOffset == 0) {
          throw const GitObjectFormatException(
            'Pack index contains an invalid zero offset.',
          );
        }
        smallOffsets.add(packedOffset);
        largeOffsetReferences.add(-1);
      }
    }

    var cumulative = 0;
    for (var index = 0; index < 256; index++) {
      cumulative += seenByFirstByte[index];
      if (fanout[index] != cumulative) {
        throw const GitObjectFormatException(
          'Pack index fanout table does not match the object IDs.',
        );
      }
    }

    final largeOffsetsOffset = offsetsOffset + objectCount * 4;
    final packChecksumOffset = largeOffsetsOffset + largeOffsetCount * 8;
    final expectedLength = packChecksumOffset + digestLength * 2;
    if (expectedLength != bytes.length) {
      throw const GitObjectFormatException(
        'Pack index has an invalid or truncated offset table.',
      );
    }

    final data = ByteData.sublistView(bytes);
    final offsets = <int>[];
    final seenOffsets = <int>{};
    for (var index = 0; index < objectCount; index++) {
      final largeIndex = largeOffsetReferences[index];
      final offset = largeIndex < 0
          ? smallOffsets[index]
          : data.getUint64(largeOffsetsOffset + largeIndex * 8);
      if (offset < 12 || !seenOffsets.add(offset)) {
        throw const GitObjectFormatException(
          'Pack index contains an invalid or duplicate object offset.',
        );
      }
      offsets.add(offset);
    }

    final packChecksum = Uint8List.fromList(
      bytes.sublist(packChecksumOffset, packChecksumOffset + digestLength),
    );
    return GitPackIndex._(
      algorithm: algorithm,
      packChecksum: packChecksum,
      objectIds: List.unmodifiable(objectIds),
      offsets: List.unmodifiable(offsets),
      crc32Values: List.unmodifiable(crc32Values),
      idByOffset: Map<int, GitObjectId>.unmodifiable({
        for (var index = 0; index < offsets.length; index++)
          offsets[index]: objectIds[index],
      }),
    );
  }

  final GitHashAlgorithm algorithm;
  final Uint8List packChecksum;
  final List<GitObjectId> objectIds;
  final List<int> offsets;
  final List<int> crc32Values;
  final Map<int, GitObjectId> idByOffset;

  bool contains(GitObjectId id) => _indexOf(id) >= 0;

  int? offsetFor(GitObjectId id) {
    final index = _indexOf(id);
    return index < 0 ? null : offsets[index];
  }

  int? crc32For(GitObjectId id) {
    final index = _indexOf(id);
    return index < 0 ? null : crc32Values[index];
  }

  GitObjectId? idAtOffset(int offset) => idByOffset[offset];

  int _indexOf(GitObjectId id) {
    var low = 0;
    var high = objectIds.length - 1;
    while (low <= high) {
      final middle = low + ((high - low) >> 1);
      final comparison = objectIds[middle].hex.compareTo(id.hex);
      if (comparison == 0) return middle;
      if (comparison < 0) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return -1;
  }
}

/// Reads and resolves objects from one packfile and its matching index.
final class GitPackFile {
  new({required this.file, required this.index});

  final File file;
  final GitPackIndex index;

  Future<GitStoredObject?> readObject(
    GitObjectId id, {
    required Future<GitStoredObject?> Function(GitObjectId id) readExternal,
  }) async {
    final offset = index.offsetFor(id);
    if (offset == null) return null;

    late final Uint8List bytes;
    try {
      bytes = await file.readAsBytes();
    } on FileSystemException catch (error) {
      throw GitObjectFormatException(
        'Unable to read packfile ${file.path}.',
        cause: error,
        objectId: id,
      );
    }
    final digestLength = _digestLength(index.algorithm);
    if (bytes.length < 12 + digestLength ||
        ascii.decode(bytes.sublist(0, 4), allowInvalid: true) != 'PACK') {
      throw GitObjectFormatException(
        'Invalid packfile header in ${file.path}.',
        objectId: id,
      );
    }

    final version = _uint32(bytes, 4);
    if (version != 2 && version != 3) {
      throw UnsupportedGitFormatException(
        'Packfile version $version is not supported.',
      );
    }
    final objectCount = _uint32(bytes, 8);
    if (objectCount != index.objectIds.length) {
      throw GitObjectFormatException(
        'Packfile object count does not match its index.',
        objectId: id,
      );
    }
    final packEnd = bytes.length - digestLength;
    if (!_bytesEqual(
      bytes.sublist(packEnd),
      _hashBytes(bytes.sublist(0, packEnd), index.algorithm),
    )) {
      throw GitObjectFormatException(
        'Packfile checksum is invalid.',
        objectId: id,
      );
    }
    if (!_bytesEqual(bytes.sublist(packEnd), index.packChecksum)) {
      throw GitObjectFormatException(
        'Packfile checksum does not match its index.',
        objectId: id,
      );
    }

    final offsets = index.offsets.toList()..sort();
    final offsetPositions = <int, int>{
      for (var index = 0; index < offsets.length; index++)
        offsets[index]: index,
    };
    final byOffset = <int, GitObjectId>{
      for (final packedOffset in index.offsets)
        packedOffset: index.idAtOffset(packedOffset)!,
    };
    final activeOffsets = <int>{};
    return await _decodeAt(
      id: id,
      offset: offset,
      bytes: bytes,
      packEnd: packEnd,
      offsets: offsets,
      offsetPositions: offsetPositions,
      byOffset: byOffset,
      activeOffsets: activeOffsets,
      readExternal: readExternal,
    );
  }

  Future<GitStoredObject> _decodeAt({
    required GitObjectId id,
    required int offset,
    required Uint8List bytes,
    required int packEnd,
    required List<int> offsets,
    required Map<int, int> offsetPositions,
    required Map<int, GitObjectId> byOffset,
    required Set<int> activeOffsets,
    required Future<GitStoredObject?> Function(GitObjectId id) readExternal,
  }) async {
    if (!activeOffsets.add(offset)) {
      throw GitObjectFormatException(
        'Packfile contains a cyclic delta chain.',
        objectId: id,
      );
    }
    try {
      final entryIndex = offsetPositions[offset];
      if (entryIndex == null || offset >= packEnd) {
        throw GitObjectFormatException(
          'Pack index points outside the packfile.',
          objectId: id,
        );
      }
      final entryEnd = entryIndex + 1 < offsets.length
          ? offsets[entryIndex + 1]
          : packEnd;
      if (entryEnd > packEnd || entryEnd <= offset) {
        throw GitObjectFormatException(
          'Pack index contains an invalid entry boundary.',
          objectId: id,
        );
      }

      var cursor = offset;
      final firstHeaderByte = bytes[cursor++];
      final packedType = (firstHeaderByte >> 4) & 0x07;
      var declaredSize = firstHeaderByte & 0x0f;
      var sizeShift = 4;
      var headerByte = firstHeaderByte;
      while (headerByte & 0x80 != 0) {
        if (cursor >= entryEnd || sizeShift > 56) {
          throw GitObjectFormatException(
            'Malformed pack object size header.',
            objectId: id,
          );
        }
        headerByte = bytes[cursor++];
        declaredSize |= (headerByte & 0x7f) << sizeShift;
        sizeShift += 7;
      }

      GitStoredObject? baseObject;
      GitObjectType? objectType;
      if (packedType == 6) {
        if (cursor >= entryEnd) {
          throw GitObjectFormatException(
            'Truncated OFS_DELTA base reference.',
            objectId: id,
          );
        }
        var distanceByte = bytes[cursor++];
        var distance = distanceByte & 0x7f;
        while (distanceByte & 0x80 != 0) {
          if (cursor >= entryEnd || distance > (1 << 56)) {
            throw GitObjectFormatException(
              'Malformed OFS_DELTA base reference.',
              objectId: id,
            );
          }
          distanceByte = bytes[cursor++];
          distance = ((distance + 1) << 7) | (distanceByte & 0x7f);
        }
        final baseOffset = offset - distance;
        final baseId = byOffset[baseOffset];
        if (baseId == null) {
          throw GitObjectFormatException(
            'OFS_DELTA refers to an object absent from its pack index.',
            objectId: id,
          );
        }
        baseObject = await _decodeAt(
          id: baseId,
          offset: baseOffset,
          bytes: bytes,
          packEnd: packEnd,
          offsets: offsets,
          offsetPositions: offsetPositions,
          byOffset: byOffset,
          activeOffsets: activeOffsets,
          readExternal: readExternal,
        );
      } else if (packedType == 7) {
        final digestLength = _digestLength(index.algorithm);
        if (cursor + digestLength > entryEnd) {
          throw GitObjectFormatException(
            'Truncated REF_DELTA base object ID.',
            objectId: id,
          );
        }
        final baseId = GitObjectId.parse(
          _toHex(bytes, cursor, digestLength),
          algorithm: index.algorithm,
        );
        cursor += digestLength;
        final localBaseOffset = index.offsetFor(baseId);
        if (localBaseOffset != null) {
          baseObject = await _decodeAt(
            id: baseId,
            offset: localBaseOffset,
            bytes: bytes,
            packEnd: packEnd,
            offsets: offsets,
            offsetPositions: offsetPositions,
            byOffset: byOffset,
            activeOffsets: activeOffsets,
            readExternal: readExternal,
          );
        } else {
          baseObject = await readExternal(baseId);
        }
        if (baseObject == null) {
          throw GitObjectFormatException(
            'REF_DELTA base object $baseId was not found.',
            objectId: id,
          );
        }
      } else {
        objectType = switch (packedType) {
          1 => GitObjectType.commit,
          2 => GitObjectType.tree,
          3 => GitObjectType.blob,
          4 => GitObjectType.tag,
          _ => throw GitObjectFormatException(
            'Invalid packed object type $packedType.',
            objectId: id,
          ),
        };
      }

      if (cursor >= entryEnd) {
        throw GitObjectFormatException(
          'Pack object has no compressed data.',
          objectId: id,
        );
      }
      late final Uint8List inflated;
      try {
        inflated = Uint8List.fromList(
          ZLibDecoder().convert(bytes.sublist(cursor, entryEnd)),
        );
      } on Object catch (error) {
        throw GitObjectFormatException(
          'Unable to decompress packed object $id.',
          cause: error,
          objectId: id,
        );
      }
      if (inflated.length != declaredSize) {
        throw GitObjectFormatException(
          'Packed object size does not match its header.',
          objectId: id,
        );
      }
      final expectedCrc = index.crc32For(id);
      if (expectedCrc == null ||
          _crc32(bytes.sublist(offset, entryEnd)) != expectedCrc) {
        throw GitObjectFormatException(
          'Packed object CRC does not match its index.',
          objectId: id,
        );
      }

      final content = baseObject == null
          ? inflated
          : _applyDelta(baseObject.content, inflated, id);
      final type = baseObject?.type ?? objectType!;
      final serialized = <int>[
        ...ascii.encode('${type.name} ${content.length}\x00'),
        ...content,
      ];
      if (GitObjectId.hash(serialized, algorithm: index.algorithm) != id) {
        throw GitObjectFormatException(
          'Packed object hash does not match $id.',
          objectId: id,
        );
      }
      return GitStoredObject(id: id, type: type, content: content);
    } finally {
      activeOffsets.remove(offset);
    }
  }
}

Uint8List _applyDelta(List<int> base, List<int> delta, GitObjectId id) {
  var cursor = 0;
  final baseSize = _readDeltaVarint(delta, cursor, id);
  cursor = baseSize.nextOffset;
  final resultSize = _readDeltaVarint(delta, cursor, id);
  cursor = resultSize.nextOffset;
  if (baseSize.value != base.length) {
    throw GitObjectFormatException(
      'Delta base size does not match the resolved object.',
      objectId: id,
    );
  }

  final result = BytesBuilder(copy: false);
  var written = 0;
  while (cursor < delta.length) {
    final opcode = delta[cursor++];
    if (opcode == 0) {
      throw GitObjectFormatException(
        'Delta contains an invalid zero opcode.',
        objectId: id,
      );
    }
    if (opcode & 0x80 == 0) {
      final copyLength = opcode;
      if (cursor + copyLength > delta.length ||
          written + copyLength > resultSize.value) {
        throw GitObjectFormatException(
          'Delta insert instruction exceeds its bounds.',
          objectId: id,
        );
      }
      result.add(delta.sublist(cursor, cursor + copyLength));
      cursor += copyLength;
      written += copyLength;
      continue;
    }

    var copyOffset = 0;
    var copyLength = 0;
    for (var byteIndex = 0; byteIndex < 4; byteIndex++) {
      if (opcode & (1 << byteIndex) != 0) {
        if (cursor >= delta.length) {
          throw GitObjectFormatException(
            'Truncated delta copy offset.',
            objectId: id,
          );
        }
        copyOffset |= delta[cursor++] << (byteIndex * 8);
      }
    }
    for (var byteIndex = 0; byteIndex < 3; byteIndex++) {
      if (opcode & (1 << (byteIndex + 4)) != 0) {
        if (cursor >= delta.length) {
          throw GitObjectFormatException(
            'Truncated delta copy length.',
            objectId: id,
          );
        }
        copyLength |= delta[cursor++] << (byteIndex * 8);
      }
    }
    if (copyLength == 0) copyLength = 0x10000;
    if (copyOffset + copyLength > base.length ||
        written + copyLength > resultSize.value) {
      throw GitObjectFormatException(
        'Delta copy instruction exceeds its bounds.',
        objectId: id,
      );
    }
    result.add(base.sublist(copyOffset, copyOffset + copyLength));
    written += copyLength;
  }

  if (written != resultSize.value) {
    throw GitObjectFormatException(
      'Delta result size does not match its instructions.',
      objectId: id,
    );
  }
  return result.takeBytes();
}

({int value, int nextOffset}) _readDeltaVarint(
  List<int> bytes,
  int offset,
  GitObjectId id,
) {
  var value = 0;
  var shift = 0;
  var cursor = offset;
  while (true) {
    if (cursor >= bytes.length || shift > 56) {
      throw GitObjectFormatException(
        'Malformed delta size header.',
        objectId: id,
      );
    }
    final byte = bytes[cursor++];
    value |= (byte & 0x7f) << shift;
    if (byte & 0x80 == 0) return (value: value, nextOffset: cursor);
    shift += 7;
  }
}

int _digestLength(GitHashAlgorithm algorithm) => switch (algorithm) {
  GitHashAlgorithm.sha1 => 20,
  GitHashAlgorithm.sha256 => 32,
};

List<int> _hashBytes(List<int> bytes, GitHashAlgorithm algorithm) =>
    switch (algorithm) {
      GitHashAlgorithm.sha1 => sha1.convert(bytes).bytes,
      GitHashAlgorithm.sha256 => sha256.convert(bytes).bytes,
    };

int _uint32(List<int> bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

String _toHex(List<int> bytes, int offset, int length) => bytes
    .sublist(offset, offset + length)
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

bool _bytesEqual(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

int _crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}
