import 'dart:typed_data';

import 'package:lazily/ipc.dart' show msgpackToJson;
import 'package:lazily/lazily.dart';
import 'package:lazily/src/view.dart';
import 'package:test/test.dart';

/// Every walk whose depth follows the data uses an explicit stack, so depth is
/// limited by memory and not by the call stack (about 10,000 frames).
const _deep = 100000;

OpId _id(int counter, int peer) => OpId(counter, peer);

/// Read, export, apply, rebuild, edit and merge a replica of [text].
void _exercise(TextCrdt crdt, String text) {
  expect(crdt.text() == text, isTrue, reason: 'read');
  expect(crdt.len(), text.length);

  final ops = crdt.deltaSince({});
  expect(ops.length, text.length);
  final applied = TextCrdt(90)..applyDelta(ops.reversed.toList());
  expect(applied.text() == text, isTrue, reason: 'remote ops');

  final fork = crdt.fork(91);
  final middle = text.length ~/ 2;
  fork.insert(middle, '|');
  fork.delete(0);
  crdt.merge(fork);
  final edited = '${text.substring(1, middle)}|${text.substring(middle)}';
  expect(crdt.text() == edited, isTrue, reason: 'merge');
  expect(crdt.gcWith((_) => true), lessThanOrEqualTo(1));
  expect(crdt.text() == edited, isTrue, reason: 'collect');
}

String _letters(int n) =>
    String.fromCharCodes([for (var i = 0; i < n; i++) 97 + i % 26]);

void main() {
  group('text', () {
    for (final n in [20000, 400000]) {
      final text = _letters(n);

      test('$n characters typed by one author', () {
        _exercise(TextCrdt.fromStr(1, text), text);
      });

      test('$n characters by two authors in turn', () {
        final ops = [
          for (var i = 1; i <= n; i++)
            TextOp(
              id: _id(i, 1 + i % 2),
              ch: text[i - 1],
              origin: i == 1 ? null : _id(i - 1, 1 + (i - 1) % 2),
            ),
        ];
        _exercise(TextCrdt(3)..applyDelta(ops), text);
        final rebuilt = TextCrdt.fromDocumentOrder(
            4, [for (final op in ops) TextRun(op.id, op.ch)]);
        _exercise(rebuilt, text);
      });

      test('$n characters in reverse at one position', () {
        final ops = [
          for (var i = 1; i <= n; i++) TextOp(id: _id(i, 1), ch: text[n - i]),
        ];
        _exercise(TextCrdt(3)..applyDelta(ops), text);
        final rebuilt = TextCrdt.fromDocumentOrder(
            4, [for (final op in ops.reversed) TextRun(op.id, op.ch)]);
        _exercise(rebuilt, text);
      });
    }

    test('20000 single keystrokes, forward and in reverse', () {
      final text = _letters(20000);
      final forward = TextCrdt(1);
      final backward = TextCrdt(1);
      for (var i = 0; i < text.length; i++) {
        forward.insert(i, text[i]);
        backward.insert(0, text[text.length - 1 - i]);
      }
      _exercise(forward, text);
      _exercise(backward, text);
    });
  });

  test('collecting a long chain that a peer deleted', () {
    final chain = TextCrdt.fromStr(1, _letters(_deep)).deltaSince({});
    final crdt = TextCrdt(3)
      ..applyDelta([
        // Descending delete ids, so that no two elements share a run.
        for (final op in chain)
          TextOp(
            id: op.id,
            ch: op.ch,
            origin: op.origin,
            deleted: _id(3 * _deep - op.id.counter, 2),
          ),
      ]);
    expect(crdt.gcWith((_) => true), _deep);
    expect(crdt.deltaSince({}), isEmpty);
  });

  test('a fractional key as long as its neighbour', () {
    final lo = Uint8List(_deep)..fillRange(0, _deep, 255);
    final key = keyBetween(lo, null);
    expect(key.length, _deep + 1);
    expect(key.last, 128);
    expect(key.take(_deep).every((byte) => byte == 255), isTrue);
  });

  test('a deeply nested lossless tree', () {
    final tree = LosslessTreeCrdt(1);
    var parent = TreeNodeId.root;
    for (var i = 0; i < _deep; i++) {
      parent = tree.createNode(parent, null, const NodeSeedElement('e'));
    }
    tree.createNode(parent, null, const NodeSeedLeaf(LeafKind.raw, 'leaf'));
    expect(tree.render(), 'leaf');
    final other = LosslessTreeCrdt(2)
      ..applyUpdate(tree.diff(TreeVersionFrontier()));
    expect(other.render(), 'leaf');
    expect(tree.fork(3).render(), 'leaf');
  });

  test('a nested lossless tree delivered in reverse', () {
    final tree = LosslessTreeCrdt(1);
    var parent = TreeNodeId.root;
    for (var i = 0; i < _deep; i++) {
      parent = tree.createNode(parent, null, const NodeSeedElement('e'));
    }
    tree.createNode(parent, null, const NodeSeedLeaf(LeafKind.raw, 'leaf'));
    final ops = tree.diff(TreeVersionFrontier()).ops.reversed.toList();
    expect(
        (LosslessTreeCrdt(2)..applyUpdate(TreeUpdate(ops))).render(), 'leaf');
  });

  group('a deep semantic tree', () {
    SemTree<int, int> build(Context ctx) {
      var spec = TreeNodeSpec(id: 'n0', value: 1);
      for (var i = 1; i < _deep; i++) {
        spec = TreeNodeSpec(
          id: 'n$i',
          value: 1,
          children: TreeNodeChildren(values: {spec.id: spec}),
        );
      }
      return SemTree.build<int, int>(ctx, spec,
          (value, children) => children.fold(value, (a, b) => a + b));
    }

    test('reads and edits', () {
      final tree = build(Context());
      expect(tree.value(), _deep);
      tree.setValue('n0', 5);
      expect(tree.value(), _deep + 4);
    });

    test('read first through its handle in an effect, and after a clear', () {
      final ctx = Context();
      final tree = build(ctx);
      final seen = <Object?>[];
      ctx.effect((cx) {
        seen.add(cx.get(tree.rootHandle()));
        return null;
      });
      tree.setValue('n0', 2);
      ctx.clear();
      expect(tree.value(), _deep + 1);
      expect(seen, [_deep, _deep + 1]);
    });
  });

  test('a deeply nested chart', () {
    final chart = ChartDef.fromJson({
      'initial': 's0',
      'states': {
        for (var i = 0; i < _deep; i++)
          's$i': {
            if (i > 0) 'parent': 's${i - 1}',
            if (i < _deep - 1) 'initial': 's${i + 1}',
          },
      },
    });
    expect(chart.depth('s${_deep - 1}'), _deep - 1);
    expect(StateChart(Context(), chart).activeLeaves(), ['s${_deep - 1}']);
  });

  test('a parent cycle that entry does not reach is refused', () {
    expect(
      () => ChartDef.fromJson({
        'initial': 'c',
        'states': {
          'a': {'parent': 'b', 'initial': 'b'},
          'b': {'parent': 'a', 'initial': 'a'},
          'c': <String, Object?>{},
        },
      }),
      throwsStateError,
    );
  });

  group('a deep view document', () {
    Map<String, Object?> doc(Map<String, Object?> nodes) => {
          'id': 'v',
          'root': 'n0',
          'signals': {
            's': {'initial': 1},
          },
          'nodes': nodes,
        };

    test('nodes', () {
      final view = View.install(doc({
        for (var i = 0; i < _deep; i++)
          'n$i': {
            'role': 'region',
            if (i < _deep - 1) 'children': ['n${i + 1}'],
          },
      }));
      final layout = view.layoutJson();
      expect(layout.length, _deep);
      expect(layout.last['id'], 'n${_deep - 1}');
    });

    test('expressions and effects', () {
      Object? expr = {
        'op': 'ref',
        'args': ['s'],
      };
      Object? effect = {
        'op': 'set',
        'args': ['s', 7],
      };
      for (var i = 0; i < _deep; i++) {
        expr = {
          'op': 'concat',
          'args': [expr],
        };
        effect = {
          'op': 'batch',
          'args': [effect],
        };
      }
      final view = View.install(doc({
        'n0': {
          'role': 'button',
          'text': expr,
          'effects': {'activate': effect},
        },
      }));
      expect(view.expressionsJson(), {'n0.text': '1'});
      expect(view.dispatchJson('n0', 'activate', null), [
        {'op': 'set', 'signal': 's', 'value': 7},
      ]);
      expect(view.expressionsJson(), {'n0.text': '7'});
    });
  });

  test('a deeply nested frame', () {
    final bytes = Uint8List(_deep + 1)..fillRange(0, _deep, 0x91);
    bytes[_deep] = 0x05;
    var value = msgpackToJson(bytes);
    for (var i = 0; i < _deep; i++) {
      value = (value! as List<Object?>).single;
    }
    expect(value, 5);
  });
}
