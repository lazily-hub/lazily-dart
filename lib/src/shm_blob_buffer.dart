/// The canonical blob arena over a flat buffer (protocol.md § Shared-memory
/// IPC, `conformance/arena_blob.json`).
///
/// A 40-byte little-endian header stands before each payload: magic `LZSH`
/// (`u32`), version and header length (`u16`), then generation, epoch, length
/// and FNV-1a-64 checksum (`u64`). The bytes are those of `ShmBlobArena` in
/// lazily-rs, lazily-py, lazily-go and lazily-zig, so either side can read a
/// buffer that the other one filled.
library;

import 'dart:typed_data';

import 'ipc.dart';

/// Why a blob could not be written or read.
class ShmBlobException implements Exception {
  /// Creates an exception described by [message].
  const ShmBlobException(this.message);

  /// Human-readable description of the fault.
  final String message;

  @override
  String toString() => 'ShmBlobException: $message';
}

/// The FNV-1a-64 of [bytes], as the 64 bits of an `int`.
///
/// `Fnv1a64` gives the same digest on every target. This one is for native code
/// only, where one multiplication per byte is enough.
int shmChecksum(Uint8List bytes) {
  var hash = 0xcbf29ce484222325;
  for (var i = 0; i < bytes.length; i++) {
    hash = (hash ^ bytes[i]) * 0x100000001b3;
  }
  return hash;
}

/// A fixed-capacity blob arena in one [Uint8List].
///
/// A write that does not fit behind the previous one starts again at the front.
/// The generation in the header then refuses the descriptors it overwrote.
///
/// Contrast `ShmBlobArena`, which keeps one list per blob and lives in one
/// isolate.
class ShmBlobBuffer {
  /// An arena over the caller's [bytes], which it reads and writes in place.
  ShmBlobBuffer(this.bytes) : _data = ByteData.sublistView(bytes) {
    if (bytes.length <= headerLength) {
      throw ShmBlobException('a capacity of ${bytes.length} bytes is below the '
          'minimum of ${headerLength + 1}');
    }
  }

  /// An arena over [capacity] new bytes.
  ShmBlobBuffer.withCapacity(int capacity) : this(Uint8List(capacity));

  /// The length of the header before each payload.
  static const int headerLength = 40;

  static const int _magic = 0x4c5a5348; // "LZSH"
  static const int _version = 1;

  /// The whole arena.
  final Uint8List bytes;

  final ByteData _data;
  int _next = 0;
  int _generation = 0;

  /// Writes [payload] and returns its descriptor, whose offset is that of the
  /// header. Throws [ShmBlobException] if the arena is too small.
  ShmBlobRef write(int epoch, List<int> payload) {
    final body = Uint8List.fromList(payload);
    final total = headerLength + body.length;
    if (total > bytes.length) {
      throw ShmBlobException('a payload of ${body.length} bytes exceeds the '
          'maximum of ${bytes.length - headerLength}');
    }
    final offset = _next + total > bytes.length ? 0 : _next;
    final ref = ShmBlobRef(
      offset: offset,
      len: body.length,
      generation: _generation + 1,
      epoch: epoch,
      checksum: shmChecksum(body),
    );
    _generation++;
    _next = offset + total;
    _data
      ..setUint32(offset, _magic, Endian.little)
      ..setUint16(offset + 4, _version, Endian.little)
      ..setUint16(offset + 6, headerLength, Endian.little)
      ..setUint64(offset + 8, ref.generation, Endian.little)
      ..setUint64(offset + 16, ref.epoch, Endian.little)
      ..setUint64(offset + 24, ref.len, Endian.little)
      ..setUint64(offset + 32, ref.checksum, Endian.little);
    bytes.setAll(offset + headerLength, body);
    return ref;
  }

  /// The payload of [ref] in place, not a copy.
  ///
  /// Throws [ShmBlobException] if [ref] is outside the arena, or the header or
  /// the payload there is not the one it names.
  Uint8List read(ShmBlobRef ref) {
    final offset = ref.offset;
    final room = bytes.length - headerLength;
    if (offset > room || ref.len > room - offset) {
      throw ShmBlobException('$ref is outside the ${bytes.length} byte arena');
    }
    void match(String field, int found, int wanted) {
      if (found != wanted) {
        throw ShmBlobException('the header at $offset has another $field');
      }
    }

    match('magic', _data.getUint32(offset, Endian.little), _magic);
    match('version', _data.getUint16(offset + 4, Endian.little), _version);
    match('header length', _data.getUint16(offset + 6, Endian.little),
        headerLength);
    match('generation', _data.getUint64(offset + 8, Endian.little),
        ref.generation);
    match('epoch', _data.getUint64(offset + 16, Endian.little), ref.epoch);
    match('length', _data.getUint64(offset + 24, Endian.little), ref.len);
    match(
        'checksum', _data.getUint64(offset + 32, Endian.little), ref.checksum);
    final from = offset + headerLength;
    final payload = Uint8List.sublistView(bytes, from, from + ref.len);
    if (shmChecksum(payload) != ref.checksum) {
      throw ShmBlobException('the payload at $offset does not have the '
          'checksum of its header');
    }
    return payload;
  }
}
