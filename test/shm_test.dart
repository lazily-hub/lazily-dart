@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:lazily/ipc.dart';
import 'package:lazily/shm.dart';
import 'package:lazily/src/fnv1a64.dart';
import 'package:lazily/src/wire_json.dart';
import 'package:test/test.dart';

import 'conformance_manifest.dart';

/// The shared-memory blob path: the canonical arena bytes, the region between
/// processes, and descriptors with a full 64-bit checksum on the wire.

BigInt _u64(int bits) => BigInt.from(bits).toUnsigned(64);

IpcMessage _cellSet(List<int> payload) =>
    IpcMessage.ofDelta(Delta.next(1, [DeltaOp.cellSet(1, payload)]));

ShmBlobRef _descriptor(IpcMessage message) =>
    (((message as IpcMessageDelta).value.ops.single as DeltaOpCellSet).payload
            as IpcValueSharedBlob)
        .blob;

/// [ref] with some fields replaced.
ShmBlobRef _with(ShmBlobRef ref,
        {int? offset, int? len, int? generation, int? epoch, int? checksum}) =>
    ShmBlobRef(
      offset: offset ?? ref.offset,
      len: len ?? ref.len,
      generation: generation ?? ref.generation,
      epoch: epoch ?? ref.epoch,
      checksum: checksum ?? ref.checksum,
      backend: ref.backend,
    );

/// Descriptors that differ from [ref] in one field each.
Iterable<ShmBlobRef> _forged(ShmBlobRef ref) => [
      for (final offset in [0, 1, ref.offset + 1, 1 << 20, 0x7fffffffffffffff])
        if (offset != ref.offset) _with(ref, offset: offset),
      for (final len in [0, ref.len - 1, ref.len + 1, 0x7fffffffffffffff])
        _with(ref, len: len),
      _with(ref, generation: ref.generation + 1),
      _with(ref, epoch: ref.epoch + 1),
      _with(ref, checksum: ref.checksum ^ 1),
    ];

void main() {
  group('the arena', () {
    test('writes the canonical header (arena_blob.json)', () {
      const name = 'arena_blob.json';
      final fixture = attributeFixture(decodeWireJson(specReadFixture(name)))
          as Map<String, dynamic>;
      expect(fixture['kind'], 'Arena');
      final input = fixture['input'] as Map<String, dynamic>;
      final payload = (input['payload'] as List).cast<int>();
      final arena = ShmBlobBuffer.withCapacity(input['capacity'] as int);
      final ref = arena.write(input['epoch'] as int, payload);

      final descriptor = ref.toWire();
      final assertions = assertionsOf(fixture['assertions'], name);
      assertKey(assertions, 'capacity', arena.bytes.length, name);
      assertKey(assertions, 'epoch', ref.epoch, name);
      assertKey(assertions, 'header_len', ShmBlobBuffer.headerLength, name);
      assertKey(assertions, 'magic',
          String.fromCharCodes(arena.bytes.sublist(0, 4).reversed), name);
      assertKey(assertions, 'payload_len', ref.len, name);
      assertKeyDeep(assertions, 'descriptor', descriptor, name);

      final expected = assertionsOf(fixture['expected'], name);
      assertKeyDeep(expected, 'descriptor', descriptor, name);
      const header = ShmBlobBuffer.headerLength;
      assertKey(expected, 'header_bytes', arena.bytes.sublist(0, header), name);
      assertKey(expected, 'payload_region',
          arena.bytes.sublist(header, header + ref.len), name);
      expect(arena.read(ref), payload);
    }, skip: specCorpusExists ? null : 'no lazily-spec checkout');

    test('the checksum is the portable FNV-1a-64', () {
      for (final text in ['', 'a', 'hello world', 'ünïcödé 😀']) {
        final bytes = utf8.encode(text);
        final portable = Fnv1a64()..addBytes(bytes);
        expect(shmChecksum(bytes), u64ToInt(portable.hi, portable.lo));
      }
    });

    test('starts again at the front, which ends the blob it overwrites', () {
      final arena = ShmBlobBuffer.withCapacity(100);
      final first = arena.write(1, [1, 2, 3]);
      final second = arena.write(1, [4, 5]);
      expect(second.offset, 43);
      expect(arena.read(first), [1, 2, 3]);
      final third = arena.write(1, [6]);
      expect(third.offset, 0);
      expect(arena.read(third), [6]);
      expect(arena.read(second), [4, 5]);
      expect(() => arena.read(first), throwsA(isA<ShmBlobException>()));
      expect(arena.write(1, List.filled(60, 7)).len, 60);
      expect(() => arena.write(1, List.filled(61, 7)),
          throwsA(isA<ShmBlobException>()));
      expect(() => ShmBlobBuffer.withCapacity(40),
          throwsA(isA<ShmBlobException>()));
    });

    test('refuses a descriptor or a header that does not match', () {
      final arena = ShmBlobBuffer.withCapacity(200)..write(3, [9]);
      final ref = arena.write(3, [1, 2, 3]);
      for (final forged in _forged(ref)) {
        expect(() => arena.read(forged), throwsA(isA<ShmBlobException>()),
            reason: '$forged');
      }
      for (var i = ref.offset; i < ref.offset + 43; i++) {
        arena.bytes[i] ^= 1;
        expect(() => arena.read(ref), throwsA(isA<ShmBlobException>()),
            reason: 'byte $i');
        arena.bytes[i] ^= 1;
      }
      // A second arena over the same memory reads what the first one wrote.
      expect(ShmBlobBuffer(arena.bytes).read(ref), [1, 2, 3]);
    });
  });

  group('the region', () {
    late String name;
    var count = 0;
    setUp(() => name = 'lazily-dart-test-$pid-${count++}');
    tearDown(() => ShmBackend.unlink(name));

    test('another process reads what this one spilled', () async {
      final region = ShmBackend.create(name, capacity: 1 << 21);
      final child = await Process.start(
          Platform.resolvedExecutable, ['run', 'test/shm_reader.dart', name]);
      final replies = StreamIterator(
          child.stdout.transform(utf8.decoder).transform(const LineSplitter()));
      final errors = child.stderr.transform(utf8.decoder).join();
      Future<String> resolve(IpcMessage message) async {
        child.stdin.add(message.encodeJson());
        child.stdin.writeln();
        if (!await replies.moveNext()) fail('the reader: ${await errors}');
        return replies.current;
      }

      IpcMessage? last;
      var wide = 0;
      for (final payload in [
        <int>[],
        for (var i = 0; i < 20; i++) utf8.encode('payload $i'),
        List.generate(1 << 20, (i) => i * 7 % 256),
      ]) {
        final spilled = spillMessage(_cellSet(payload), region, 0);
        expect(spilled.spilledBytes, payload.length);
        if (_descriptor(spilled.message).checksum < 0) wide++;
        expect(await resolve(spilled.message), base64.encode(payload));
        last = spilled.message;
      }
      expect(wide, greaterThan(3), reason: 'checksums above 2^63 - 1');

      region.advanceEpoch();
      expect(await resolve(last!), 'none');
      await child.stdin.close();
      expect(await child.exitCode, 0);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('has the layout of the other bindings', () {
      final region = ShmBackend.create(name, capacity: 200)..advanceEpoch();
      final ref = region.write(utf8.encode('abc'));
      final file = File('/dev/shm/$name').readAsBytesSync();
      expect(file.length, 200);
      final data = ByteData.sublistView(file);
      int at(int offset) => data.getUint64(offset, Endian.little);
      expect([for (var i = 0; i < 40; i += 8) at(i)],
          [0x4c5a5348424c4f42, 200, 40 + 24 + 3, 1, 1]);
      expect([at(40), at(48), at(56)], [1, 3, 0xe71fa2190541574b]);
      expect(utf8.decode(file.sublist(64, 67)), 'abc');
      expect(ref.toWire(), {
        'offset': 64,
        'len': 3,
        'generation': 1,
        'epoch': 1,
        'checksum': _u64(0xe71fa2190541574b),
      });
    });

    test('refuses a descriptor that does not match', () {
      final region = ShmBackend.create(name, capacity: 4096)..write([9]);
      final ref = region.write([1, 2, 3]);
      expect(region.readView(ref), [1, 2, 3]);
      for (final forged in [
        ..._forged(ref),
        ref.withBackend(BlobBackendKind.arrow),
        _with(ref, offset: 4096, len: 0),
        _with(ref, offset: 4097, len: 0),
      ]) {
        expect(region.readView(forged), isNull, reason: '$forged');
      }
    });

    test('refuses a blob that does not fit, and takes one that does', () {
      final region = ShmBackend.create(name, capacity: 100);
      expect(() => region.write(List.filled(37, 1)),
          throwsA(isA<ShmBlobException>()));
      final ref = region.write(List.filled(36, 1));
      expect(region.readView(ref), List.filled(36, 1));
      expect(() => region.write([]), throwsA(isA<ShmBlobException>()));
      expect(() => ShmBackend.create(name, capacity: 64),
          throwsA(isA<ShmBlobException>()));
    });

    test('a capacity that the system does not have is refused', () {
      expect(() => ShmBackend.create(name, capacity: 1 << 60),
          throwsA(isA<ShmBlobException>()));
      expect(File('/dev/shm/$name').existsSync(), isFalse);
    });

    test('only the creator writes', () {
      final region = ShmBackend.create(name);
      final reader = ShmBackend.open(name);
      expect(reader.capacity, region.capacity);
      expect(() => reader.write([1]), throwsStateError);
      expect(reader.advanceEpoch, throwsStateError);
      region.advanceEpoch();
      expect(reader.epoch, 1);
    });

    test('a new region of the same name leaves the old one readable', () {
      final old = ShmBackend.create(name);
      final ref = old.write([1, 2]);
      final reader = ShmBackend.open(name);
      ShmBackend.create(name, capacity: 100);
      expect(reader.readView(ref), [1, 2]);
      expect(ShmBackend.open(name).readView(ref), isNull);
    });

    test('a file that is not a region is refused', () {
      final file = File('/dev/shm/$name');
      expect(() => ShmBackend.open(name), throwsA(isA<ShmBlobException>()));
      void refused(List<int> bytes) {
        file.writeAsBytesSync(bytes);
        expect(() => ShmBackend.open(name), throwsA(isA<ShmBlobException>()));
      }

      refused([]);
      refused(List.filled(40, 0));
      refused(List.filled(100, 0));
      Uint8List header(int capacity) => Uint8List(100)
        ..buffer.asUint64List(0, 2).setAll(0, [0x4c5a5348424c4f42, capacity]);
      refused(header(101)); // More than the file holds.
      refused(header(40));
      refused(header(-1));
      file.writeAsBytesSync(header(100));
      expect(ShmBackend.open(name).capacity, 100);
    });

    test('names', () {
      for (final bad in ['', '/', 'a/b', '//a', 'a\u0000b', 'a' * 255]) {
        expect(() => ShmBackend.create(bad), throwsArgumentError, reason: bad);
      }
      ShmBackend.create('/$name');
      expect(ShmBackend.unlink(name), isTrue);
      expect(ShmBackend.unlink(name), isFalse);
    });

    test('a view outlives close, and the memory is unmapped after it',
        () async {
      int mappings() => File('/proc/self/maps')
          .readAsLinesSync()
          .where((line) => line.contains(name))
          .length;

      Future<int> maximumAfterGarbage(int wanted) async {
        for (var i = 0; i < 400 && mappings() > wanted; i++) {
          List.generate(20, (_) => Uint8List(1 << 20));
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        return mappings();
      }

      Uint8List? view = () {
        final region = ShmBackend.create(name, capacity: 1 << 16);
        final ref = region.write(List.filled(1000, 5));
        final view = region.readView(ref)!;
        region.close();
        region.close();
        expect(() => region.readView(ref), throwsStateError);
        expect(() => region.write([1]), throwsStateError);
        expect(() => region.epoch, throwsStateError);
        return view;
      }();
      expect(await maximumAfterGarbage(0), 1);
      expect(view, List.filled(1000, 5));
      view = null;
      expect(await maximumAfterGarbage(0), 0);
    });

    test('a handle cannot be sent to another isolate', () {
      final region = ShmBackend.create(name);
      expect(() => ReceivePort().sendPort.send(region), throwsArgumentError);
    });
  });

  group('a checksum above 2^63 - 1', () {
    String frame(String checksum, [String more = '']) =>
        '{"Delta":{"base_epoch":1,"epoch":2,"ops":[{"CellSet":{"node":1,'
        '"payload":{"SharedBlob":{"offset":0,"len":31,"generation":1,"epoch":9,'
        '"checksum":$checksum}}}}$more]}}';
    const wide = '13098019626228322701';

    test('round-trips through every codec', () {
      for (final checksum in [
        '0', '987654321', '9223372036854775807', //
        '9223372036854775808', wide, '18446744073709551615',
      ]) {
        final message = IpcMessage.decodeJson(frame(checksum));
        expect(_u64(_descriptor(message).checksum), BigInt.parse(checksum));
        expect(utf8.decode(message.encodeJson()), frame(checksum));
        expect(utf8.decode(message.encodeJsonStreaming()), frame(checksum));
        expect(decodeMsgpack(encodeMsgpack(message)), message);
        expect(validateBlobRef(_descriptor(message)), isTrue);
      }
    });

    test('at every place that carries a descriptor', () {
      final ref =
          ShmBlobRef(offset: 0, len: 1, generation: 1, epoch: 1, checksum: -1);
      final stamp = WireStamp(wallTime: 1, logical: 0, peer: 1);
      for (final message in [
        IpcMessage.ofSnapshot(Snapshot(
            epoch: 1,
            nodes: [NodeSnapshot.sharedBlob(1, 'x', ref)],
            edges: [],
            roots: [])),
        IpcMessage.ofCrdtSync(CrdtSync(frontier: [], ops: [
          CrdtOp(node: 1, stamp: stamp, state: IpcValueSharedBlob(ref)),
        ])),
      ]) {
        final json = utf8.decode(message.encodeJson());
        expect(json, contains('"checksum":18446744073709551615'));
        expect(utf8.decode(message.encodeJsonStreaming()), json);
        expect(IpcMessage.decodeJson(json), message);
        expect(decodeMsgpack(encodeMsgpack(message)), message);
      }
    });

    test('is exact beside other numbers and strings', () {
      final text = frame(
          wide,
          ',{"NodeAdd":{"node":2,"type_tag":"\\"checksum\\":$wide",'
          '"state":"Opaque"}},{"SlotValue":{"node":3,"payload":{"SharedBlob":'
          '{"offset":0,"len":1,"generation":1,"epoch":9,'
          '"checksum": 9223372036854775809 }}}}');
      final message = IpcMessage.decodeJson(text);
      expect(utf8.decode(message.encodeJson()),
          text.replaceAll(' 9223372036854775809 ', '9223372036854775809'));
    });

    test('is refused when it is not a u64', () {
      for (final bad in [
        '-1', '18446744073709551616', '-$wide', '1.3e19', '$wide.0', //
        '"$wide"', '[$wide]', 'null',
      ]) {
        expect(() => IpcMessage.decodeJson(frame(bad)), throwsFormatException,
            reason: bad);
      }
      // A key that is written with an escape is not looked for.
      expect(
          () => IpcMessage.decodeJson(
              frame(wide).replaceFirst('"checksum"', r'"\u0063hecksum"')),
          throwsFormatException);
    });

    test('is still refused in every other field', () {
      final other = frame('5').replaceFirst('"len":31', '"len":$wide');
      expect(() => IpcMessage.decodeJson(other), throwsFormatException);
      final packed = encodeMsgpack(IpcMessage.ofResyncRequest(
          ResyncRequest(fromEpoch: 0x7fffffffffffffff)));
      packed[packed.length - 8] = 0xff;
      expect(() => decodeMsgpack(packed), throwsFormatException);
      expect(() => encodeWireJson({'len': BigInt.one}), throwsArgumentError);
    });
  });
}
