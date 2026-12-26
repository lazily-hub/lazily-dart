import 'dart:math';

import 'package:lazily/lazily.dart';
import 'package:test/test.dart';

/// Every element in document order, by the definition: pre-order walk of the
/// origin tree, siblings newest first.
List<TextOp> _documentOrder(List<TextOp> ops) {
  List<TextOp> after(OpId? origin) => [
        for (final op in ops.where((op) => op.origin == origin).toList()
          ..sort((a, b) => b.id.compareTo(a.id))) ...[op, ...after(op.id)],
      ];
  return after(null);
}

String _text(List<TextOp> ops) => [
      for (final op in _documentOrder(ops))
        if (op.deleted == null) op.ch,
    ].join();

Set<String> _graph(TextCrdt crdt) =>
    {for (final op in crdt.deltaSince({})) '${op.toWire()}'};

void _edit(TextCrdt crdt, Random random) {
  final at = random.nextInt(crdt.len() + 1);
  if (random.nextInt(3) == 0) {
    for (var i = random.nextInt(4); i >= 0; i--) {
      crdt.delete(at);
    }
  } else {
    crdt.insertStr(
        at, 'xé😀yz'.substring(0, const [1, 2, 4, 6][random.nextInt(4)]));
  }
}

void main() {
  test('concurrent edits in any delivery order match the definition', () {
    for (var seed = 0; seed < 40; seed++) {
      final random = Random(seed);
      final replicas = [for (var i = 1; i <= 3; i++) TextCrdt(i)];
      for (var step = 0; step < 40; step++) {
        final replica = replicas[random.nextInt(3)];
        _edit(replica, random);
        // A shuffled part of another replica: origins may arrive late.
        final ops = replicas[random.nextInt(3)].deltaSince({})..shuffle(random);
        replica.applyDelta(ops.take(random.nextInt(ops.length + 1)).toList());
        expect(replica.text(), _text(replica.deltaSince({})));
      }
      for (final replica in replicas) {
        for (final other in replicas) {
          replica.merge(other);
        }
      }
      replicas.first.merge(replicas.last);
      expect(_graph(replicas.first), _graph(replicas.last));
      expect(replicas.first.text(), replicas.last.text());
    }
  });

  test('fromDocumentOrder rebuilds origins from order and ids', () {
    for (var seed = 0; seed < 40; seed++) {
      final random = Random(seed);
      final replicas = [for (var i = 1; i <= 3; i++) TextCrdt(i)];
      for (var step = 0; step < 30; step++) {
        _edit(replicas[random.nextInt(3)], random);
        replicas[random.nextInt(3)].merge(replicas[random.nextInt(3)]);
      }
      final source = replicas.first;
      final loaded = TextCrdt.fromDocumentOrder(9, [
        for (final op in _documentOrder(source.deltaSince({})))
          TextRun(op.id, op.ch, deleted: op.deleted),
      ]);
      expect(loaded.text(), source.text());
      expect(_graph(loaded), _graph(source));
      expect(loaded.clock().counter, source.clock().counter);

      final base = loaded.versionVector();
      _edit(loaded, random);
      _edit(source, random);
      loaded.merge(source);
      source.applyDelta(loaded.deltaSince(base));
      expect(loaded.text(), source.text());
      expect(loaded.text(), _text(loaded.deltaSince({})));
    }
  });

  test('a run spans many characters, live or deleted', () {
    final loaded = TextCrdt.fromDocumentOrder(2, const [
      TextRun(OpId(1, 1), 'a😀b'),
      TextRun(OpId(4, 1), 'cd', deleted: OpId(7, 1)),
      TextRun(OpId(6, 1), 'e'),
    ]);
    expect(loaded.text(), 'a😀be');
    expect(loaded.len(), 4);
    expect(loaded.tombstoneCount(), 2);
    expect(loaded.versionVector(), {1: 8});
    expect(loaded.deltaSince({1: 7}).single.toWire(), {
      'id': {'counter': 5, 'peer': 1},
      'ch': 'd',
      'origin': {'counter': 4, 'peer': 1},
      'deleted': {'counter': 8, 'peer': 1},
    });
  });
}
