/// The `shm` blob backend: a named POSIX shared-memory region that several
/// processes map (`docs/zero-copy-transport.md`).
///
/// The region has the layout of `ShmBackend` in lazily-rs, lazily-go and
/// lazily-zig, all little-endian `u64`: magic `LZSHBLOB`, capacity, write
/// offset, generation and epoch, then for each blob its generation, length and
/// checksum followed by the payload.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'ipc.dart';
import 'shm_blob_buffer.dart';
import 'transport.dart';

const int _magic = 0x4c5a5348424c4f42; // "LZSHBLOB"
const int _regionHeader = 40;
const int _blobHeader = 24;

// Indexes into the region header.
const int _capacityAt = 1;
const int _nextAt = 2;
const int _generationAt = 3;
const int _epochAt = 4;

/// A [BlobBackend] in a named shared-memory region. Linux only.
///
/// The process that calls [create] writes. Any process that calls [open] with
/// the same name reads those blobs in place:
///
/// ```dart
/// // Producer.
/// final region = ShmBackend.create('app-blobs', capacity: 1 << 24);
/// final spilled = spillMessage(message, region, 4096);
///
/// // Consumer, in another process, with the message it received.
/// final router = BlobRouter()..register(ShmBackend.open('app-blobs'));
/// final bytes = router.resolve(payload);
/// ```
///
/// Only the creator writes, in Dart or in another language: `dart:ffi` has no
/// atomic addition, which writers in several processes would need.
///
/// Space is not reclaimed. When the region is full, [write] throws, and the
/// producer creates another one. The region stays until [unlink].
///
/// Another isolate calls [open] itself; a handle cannot be sent to it.
final class ShmBackend implements BlobBackend, Finalizable {
  ShmBackend._(this.name, Uint8List this._bytes, this._header,
      {required bool writable})
      : _writable = writable;

  /// Creates the region [name] with [capacity] bytes, in place of any region of
  /// that name. A process that has the old one open keeps it.
  ///
  /// Throws [ShmBlobException] if the system refuses, for example because there
  /// is not enough shared memory.
  factory ShmBackend.create(String name, {int capacity = 1 << 20}) {
    if (capacity <= _regionHeader + _blobHeader) {
      throw ShmBlobException('a capacity of $capacity bytes is below the '
          'minimum of ${_regionHeader + _blobHeader + 1}');
    }
    final libc = _Libc.instance;
    return libc.withName(name, (path) {
      libc.unlink(path);
      final file =
          libc.open(path, _Libc.readWrite | _Libc.create | _Libc.exclusive);
      if (file < 0) throw ShmBlobException('cannot create the region "$name"');
      try {
        // Reserve the memory now. A write to a page that the system cannot
        // provide later would end the process.
        final failure = libc.allocate(file, capacity);
        if (failure != 0) {
          throw ShmBlobException('cannot reserve $capacity bytes for the '
              'region "$name" (errno $failure)');
        }
        final (bytes, header) = libc.map(file, capacity, writable: true);
        header[_capacityAt] = capacity;
        header[_nextAt] = _regionHeader;
        header[_generationAt] = 0;
        header[_epochAt] = 0;
        // Last, so that no reader takes a half-written header for a region.
        header[0] = _magic;
        return ShmBackend._(name, bytes, header, writable: true);
      } on ShmBlobException {
        libc.unlink(path);
        rethrow;
      } finally {
        libc.close(file);
      }
    });
  }

  /// Opens the existing region [name] for reading.
  ///
  /// Throws [ShmBlobException] if there is none, or if it is not a blob region.
  factory ShmBackend.open(String name) {
    final libc = _Libc.instance;
    return libc.withName(name, (path) {
      final file = libc.open(path, 0);
      if (file < 0) throw ShmBlobException('there is no region "$name"');
      try {
        // The size of the file, not the capacity in the header, says how much
        // can be mapped: a read behind the end would end the process.
        final size = libc.sizeOf(file);
        if (size <= _regionHeader) {
          throw ShmBlobException('"$name" is not a blob region');
        }
        final (bytes, header) = libc.map(file, size, writable: false);
        final capacity = header[_capacityAt];
        if (header[0] != _magic ||
            capacity <= _regionHeader ||
            capacity > size) {
          throw ShmBlobException('"$name" is not a blob region');
        }
        return ShmBackend._(
            name, Uint8List.sublistView(bytes, 0, capacity), header,
            writable: false);
      } finally {
        libc.close(file);
      }
    });
  }

  /// Removes the region [name]. Its memory is freed when no process has it
  /// open. Returns false if there is none.
  static bool unlink(String name) {
    final libc = _Libc.instance;
    return libc.withName(name, (path) => libc.unlink(path) == 0);
  }

  /// The name to [open] this region with.
  final String name;

  final bool _writable;
  Uint8List? _bytes;
  Uint64List _header;

  Uint8List get _open =>
      _bytes ?? (throw StateError('the region "$name" is closed'));

  Uint8List get _writing => _writable
      ? _open
      : throw StateError('only the creator of the region "$name" writes to it');

  @override
  BlobBackendKind get kind => BlobBackendKind.shm;

  /// The size of the region in bytes.
  int get capacity => _open.length;

  /// The current validity epoch, which all handles share.
  int get epoch {
    _open;
    return _header[_epochAt];
  }

  /// Stores [bytes]. Throws [ShmBlobException] when the region is full.
  @override
  ShmBlobRef write(List<int> bytes) {
    final region = _writing;
    final payload = Uint8List.fromList(bytes);
    final at = _header[_nextAt];
    final offset = at + _blobHeader;
    final end = offset + payload.length;
    if (end > region.length) {
      throw ShmBlobException('the region "$name" has ${region.length - at} '
          'bytes left, and the blob needs ${end - at}');
    }
    final ref = ShmBlobRef(
      offset: offset,
      len: payload.length,
      generation: _header[_generationAt] + 1,
      epoch: _header[_epochAt],
      checksum: shmChecksum(payload),
    );
    ByteData.sublistView(region, at, offset)
      ..setUint64(0, ref.generation, Endian.little)
      ..setUint64(8, ref.len, Endian.little)
      ..setUint64(16, ref.checksum, Endian.little);
    region.setAll(offset, payload);
    _header[_nextAt] = end;
    _header[_generationAt] = ref.generation;
    return ref;
  }

  /// The bytes of [descriptor] in the region, or null if it does not name a
  /// blob there. The view stays valid after [close].
  @override
  BlobView readView(ShmBlobRef descriptor) {
    final region = _open;
    final offset = descriptor.offset;
    if (descriptor.backend != kind ||
        descriptor.epoch != _header[_epochAt] ||
        offset < _regionHeader + _blobHeader ||
        offset > region.length ||
        descriptor.len > region.length - offset) {
      return null;
    }
    final blob = ByteData.sublistView(region, offset - _blobHeader, offset);
    if (blob.getUint64(0, Endian.little) != descriptor.generation ||
        blob.getUint64(8, Endian.little) != descriptor.len ||
        blob.getUint64(16, Endian.little) != descriptor.checksum) {
      return null;
    }
    return Uint8List.sublistView(region, offset, offset + descriptor.len);
  }

  @override
  void advanceEpoch() {
    _writing;
    _header[_epochAt]++;
  }

  /// Ends the use of this handle. The memory is unmapped once no view from
  /// [readView] is left, so such a view never points to nothing. The region
  /// itself stays until [unlink].
  void close() {
    _bytes = null;
    _header = Uint64List(0);
  }
}

/// The few functions of the C library that this needs.
final class _Libc {
  _Libc._(DynamicLibrary lib, DynamicLibrary shm)
      : _malloc = lib.lookupFunction<Pointer<Uint8> Function(Size),
            Pointer<Uint8> Function(int)>('malloc'),
        _free = lib.lookupFunction<Void Function(Pointer<Uint8>),
            void Function(Pointer<Uint8>)>('free'),
        _shmOpen = shm.lookupFunction<
            Int Function(Pointer<Uint8>, Int, UnsignedInt),
            int Function(Pointer<Uint8>, int, int)>('shm_open'),
        unlink = shm.lookupFunction<Int Function(Pointer<Uint8>),
            int Function(Pointer<Uint8>)>('shm_unlink'),
        _allocate = lib.lookupFunction<Int Function(Int, Long, Long),
            int Function(int, int, int)>('posix_fallocate'),
        _seek = lib.lookupFunction<Long Function(Int, Long, Int),
            int Function(int, int, int)>('lseek'),
        _map = lib.lookupFunction<
            Pointer<Uint8> Function(Pointer<Uint8>, Size, Int, Int, Int, Long),
            Pointer<Uint8> Function(
                Pointer<Uint8>, int, int, int, int, int)>('mmap'),
        _unmap = lib.lookupFunction<Int Function(Pointer<Uint8>, Size),
            int Function(Pointer<Uint8>, int)>('munmap'),
        close =
            lib.lookupFunction<Int Function(Int), int Function(int)>('close');

  static final _Libc instance = _load();

  static _Libc _load() {
    if (!Platform.isLinux) {
      throw UnsupportedError('ShmBackend needs Linux, and this is '
          '${Platform.operatingSystem}. Send the payloads inline.');
    }
    final lib = DynamicLibrary.process();
    // Before glibc 2.34 the two are in a library of their own.
    return _Libc._(
        lib,
        lib.providesSymbol('shm_open')
            ? lib
            : DynamicLibrary.open('librt.so.1'));
  }

  static const int readWrite = 2; // O_RDWR
  static const int create = 0x40; // O_CREAT
  static const int exclusive = 0x80; // O_EXCL

  final Pointer<Uint8> Function(int) _malloc;
  final void Function(Pointer<Uint8>) _free;
  final int Function(Pointer<Uint8>, int, int) _shmOpen;
  final int Function(Pointer<Uint8>) unlink;
  final int Function(int, int, int) _allocate;
  final int Function(int, int, int) _seek;
  final Pointer<Uint8> Function(Pointer<Uint8>, int, int, int, int, int) _map;
  final int Function(Pointer<Uint8>, int) _unmap;
  final int Function(int) close;

  /// Unmaps a region when its list, and with it every view of it, is garbage.
  late final Finalizer<(Pointer<Uint8>, int)> _unmapper =
      Finalizer((mapping) => _unmap(mapping.$1, mapping.$2));

  int open(Pointer<Uint8> path, int flags) => _shmOpen(path, flags, 0x180);

  int allocate(int file, int size) {
    while (true) {
      final failure = _allocate(file, 0, size);
      if (failure != 4) return failure; // EINTR
    }
  }

  int sizeOf(int file) => _seek(file, 0, 2); // SEEK_END

  /// Maps the first [size] bytes of [file], and its header as numbers.
  (Uint8List, Uint64List) map(int file, int size, {required bool writable}) {
    // PROT_READ and PROT_WRITE, MAP_SHARED.
    final base = _map(nullptr, size, writable ? 3 : 1, 1, file, 0);
    if (base.address == -1) {
      throw ShmBlobException('cannot map $size bytes of shared memory');
    }
    final bytes = base.asTypedList(size);
    _unmapper.attach(bytes, (base, size));
    return (bytes, Uint64List.sublistView(bytes, 0, _regionHeader));
  }

  /// Runs [body] with [name] as the C string `/name`.
  T withName<T>(String name, T Function(Pointer<Uint8>) body) {
    final encoded = utf8.encode(name.startsWith('/') ? name : '/$name');
    if (encoded.length < 2 ||
        encoded.length > 255 ||
        encoded.contains(0) ||
        encoded.lastIndexOf(0x2f) != 0) {
      throw ArgumentError.value(name, 'name', 'is not a shared-memory name');
    }
    final path = _malloc(encoded.length + 1);
    if (path == nullptr) throw const ShmBlobException('out of memory');
    path.asTypedList(encoded.length + 1)
      ..setAll(0, encoded)
      ..[encoded.length] = 0;
    try {
      return body(path);
    } finally {
      _free(path);
    }
  }
}
