import 'dart:math';
import 'dart:typed_data';

import 'package:lazily/ipc.dart' show msgpackToJson;
import 'package:lazily/lazily.dart';
import 'package:lazily/src/view.dart';
import 'package:test/test.dart';

// The recursive walks that explicit stacks replaced, against the library on
// small random inputs. text_crdt_runs_test.dart does the same for TextCrdt.

List<int> _keyBetween(List<int>? lo, List<int>? hi) {
  final out = <int>[];
  final cap = (lo?.length ?? 0) + (hi?.length ?? 0) + 2;
  for (var i = 0; i <= cap;) {
    final a = lo != null && i < lo.length ? lo[i] : 0;
    final b = hi == null ? 256 : (i < hi.length ? hi[i] : 0);
    if (a + 1 < b) return out..add((a + b) ~/ 2);
    out.add(a);
    i++;
    if (a < b) {
      return out
        ..addAll(_keyBetween(
            lo == null ? null : (i < lo.length ? lo.sublist(i) : []), null));
    }
  }
  return out..add(128);
}

String _render(LosslessTreeCrdt tree, TreeNodeId id) =>
    tree.leafKind(id) != null
        ? tree.leafText(id)
        : [for (final child in tree.children(id)) _render(tree, child)].join();

String _stringify(Object? value) => value == null ? '' : '$value';

Object? _eval(Object? expr, Map<String, Object?> signals, Object? payload) {
  if (expr is! Map) return expr;
  final args = expr['args'] as List;
  Object? at(int i) => _eval(args[i], signals, payload);
  return switch (expr['op'] == 'call' ? 'call ${args[0]}' : expr['op']) {
    'lit' => args[0],
    'ref' => signals[args[0]],
    'if' => (at(0) as bool) ? at(1) : at(2),
    'eq' => at(0) == at(1),
    'concat' => [
        for (var i = 0; i < args.length; i++) _stringify(at(i)),
      ].join(),
    'trim' => _stringify(at(0)).trim(),
    'call event' => payload,
    'call not' => !(at(1) as bool),
    'call add' => [for (var i = 1; i < args.length; i++) at(i) as int]
        .fold<int>(0, (a, b) => a + b),
    'call len' => (at(1) as String).runes.length,
    final op => throw StateError('$op'),
  };
}

void main() {
  test('keyBetween', () {
    final random = Random(1);
    List<int> key() => [
          for (var i = random.nextInt(5); i >= 0; i--)
            const [0, 1, 127, 128, 254, 255][random.nextInt(6)],
        ];
    for (var i = 0; i < 20000; i++) {
      final lo = random.nextInt(4) == 0 ? null : key();
      final hi = random.nextInt(2) == 0 ? null : key();
      expect(
        keyBetween(lo == null ? null : Uint8List.fromList(lo),
            hi == null ? null : Uint8List.fromList(hi)),
        _keyBetween(lo, hi),
        reason: '$lo $hi',
      );
    }
  });

  test('text collection', () {
    for (var seed = 0; seed < 300; seed++) {
      final random = Random(seed);
      final crdt = TextCrdt(1);
      for (var i = 0; i < 30; i++) {
        if (random.nextInt(3) == 0 && crdt.len() > 0) {
          crdt.delete(random.nextInt(crdt.len()));
        } else {
          crdt.insertStr(random.nextInt(crdt.len() + 1), 'abc');
        }
      }
      final modulus = random.nextInt(3) + 1;
      bool stable(OpId id) => id.counter % modulus == 0;
      // Remove unreferenced stable tombstones until none is left.
      final kept = {for (final op in crdt.deltaSince({})) op.id: op};
      final before = kept.length;
      while (true) {
        final origins = {for (final op in kept.values) op.origin};
        final gone = [
          for (final op in kept.values)
            if (op.deleted != null &&
                stable(op.deleted!) &&
                !origins.contains(op.id))
              op.id,
        ];
        if (gone.isEmpty) break;
        gone.forEach(kept.remove);
      }
      final text = crdt.text();
      expect(crdt.gcWith(stable), before - kept.length);
      expect({for (final op in crdt.deltaSince({})) op.id}, kept.keys.toSet());
      expect(crdt.text(), text);
    }
  });

  test('lossless tree delivery in any order and in any batches', () {
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final tree = LosslessTreeCrdt(1);
      final parents = [TreeNodeId.root];
      final leaves = <TreeNodeId>[];
      for (var step = 0; step < 30; step++) {
        final parent = parents[random.nextInt(parents.length)];
        switch (random.nextInt(6)) {
          case 0:
            parents
                .add(tree.createNode(parent, null, const NodeSeedElement('e')));
          case 1 when leaves.isNotEmpty:
            tree.editLeaf(leaves[random.nextInt(leaves.length)], 0, 0, '+');
          case 2 when leaves.isNotEmpty:
            final leaf = leaves[random.nextInt(leaves.length)];
            if (tree.leafText(leaf).length > 1) {
              leaves.add(tree.splitLeaf(leaf, 1));
            }
          case 3 when leaves.isNotEmpty:
            tree.tombstoneNode(leaves[random.nextInt(leaves.length)]);
          default:
            leaves.add(tree.createNode(
                parent, null, NodeSeedLeaf(LeafKind.token, '<$step>')));
        }
      }
      final ops = tree.diff(TreeVersionFrontier()).ops.toList()
        ..shuffle(random);
      var other = LosslessTreeCrdt(2);
      while (ops.isNotEmpty) {
        final n = min(ops.length, random.nextInt(8) + 1);
        final batch = ops.sublist(0, n);
        ops.removeRange(0, n);
        // Redelivery while an op still waits must change nothing.
        other.applyUpdate(TreeUpdate([...batch, batch.first]));
        if (random.nextInt(6) == 0) other = other.fork(3);
      }
      expect(other.render(), tree.render());
      expect(other.diff(TreeVersionFrontier()).ops,
          tree.diff(TreeVersionFrontier()).ops);
    }
  });

  test('lossless tree render', () {
    for (var seed = 0; seed < 100; seed++) {
      final random = Random(seed);
      final tree = LosslessTreeCrdt(1);
      final elements = [TreeNodeId.root];
      final nodes = <TreeNodeId>[];
      for (var step = 0; step < 40; step++) {
        final parent = elements[random.nextInt(elements.length)];
        final siblings = tree.children(parent);
        final after = siblings.isEmpty || random.nextBool()
            ? null
            : siblings[random.nextInt(siblings.length)];
        switch (random.nextInt(6)) {
          case 0 when nodes.isNotEmpty:
            tree.tombstoneNode(nodes[random.nextInt(nodes.length)]);
          case 1 || 2:
            elements.add(
                tree.createNode(parent, after, const NodeSeedElement('e')));
            nodes.add(elements.last);
          default:
            nodes.add(tree.createNode(
                parent, after, NodeSeedLeaf(LeafKind.token, '<$step>')));
        }
        expect(tree.render(), _render(tree, TreeNodeId.root));
      }
    }
  });

  test('semantic tree values and fold order', () {
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final below = <int, List<int>>{0: []};
      for (var i = 1; i < 12; i++) {
        below[random.nextInt(i)]!.add(i);
        below[i] = [];
      }
      final values = [for (var i = 0; i < 12; i++) '$i'];
      TreeNodeSpec spec(int i) => TreeNodeSpec(
            id: '$i',
            value: values[i],
            children: TreeNodeChildren(
                values: {for (final c in below[i]!) '$c': spec(c)}),
          );
      final folds = <String>[];
      final ctx = Context();
      final tree = SemTree.build<String, String>(ctx, spec(0), (value, kids) {
        final out = '$value(${kids.join(' ')})';
        folds.add(out);
        return out;
      });
      final expected = <String>[];
      final cached = <int>{};
      String fold(int i) {
        final out =
            '${values[i]}(${[for (final c in below[i]!) fold(c)].join(' ')})';
        if (cached.add(i)) expected.add(out);
        return out;
      }

      // Nothing is computed before a read, a read computes only what it
      // needs, and it folds children first, left to right.
      expect(folds, isEmpty);
      for (final i in [random.nextInt(12), random.nextInt(12), 0]) {
        expect(tree.nodeValue('$i'), fold(i));
        expect(folds, expected);
        for (var n = 0; n < 12; n++) {
          expect(tree.isCached('$n'), cached.contains(n));
        }
      }
      final edited = random.nextInt(12);
      values[edited] = 'x';
      tree.setValue('$edited', 'x');
      expect(tree.value(), fold(0));
    }
  });

  test('a fold that throws leaves the readers above it subscribed', () {
    final ctx = Context();
    final tree = SemTree.build<int, int>(
      ctx,
      TreeNodeSpec(
        id: 'a',
        value: 1,
        children: TreeNodeChildren(values: {
          'b': TreeNodeSpec(
            id: 'b',
            value: 1,
            children: TreeNodeChildren(
                values: {'c': TreeNodeSpec(id: 'c', value: -1)}),
          ),
        }),
      ),
      (value, kids) =>
          value < 0 ? throw StateError('negative') : kids.fold(value, _add),
    );
    final seen = <Object?>[];
    ctx.effect((cx) {
      try {
        seen.add(cx.get(tree.rootHandle()));
      } on StateError catch (error) {
        seen.add(error.message);
      }
      return null;
    });
    expect(seen, ['negative']);
    tree.setValue('c', 3);
    expect(tree.value(), 5);
    expect(seen.last, 5);
  });

  test('chart depth and initial entry', () {
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final below = <int, List<int>>{0: []};
      for (var i = 1; i < 14; i++) {
        below[random.nextInt(i)]!.add(i);
        below[i] = [];
      }
      final states = <String, Object?>{};
      final parallel = {
        for (var i = 0; i < 14; i++)
          if (random.nextBool()) i,
      };
      void declare(int i, int? parent) {
        states['s$i'] = {
          if (parent != null) 'parent': 's$parent',
          if (below[i]!.isNotEmpty)
            if (parallel.contains(i))
              'parallel': true
            else
              'initial': 's${below[i]!.last}',
          'entry': ['in$i'],
        };
        for (final child in below[i]!) {
          declare(child, i);
        }
      }

      declare(0, null);
      final chart = ChartDef.fromJson({'initial': 's0', 'states': states});
      final entered = <String>[];
      void enter(int i, int depth) {
        entered.add('in$i');
        final kids = below[i]!;
        if (kids.isEmpty) return;
        for (final child in parallel.contains(i) ? kids : [kids.last]) {
          enter(child, depth + 1);
        }
      }

      void depths(int i, int depth) {
        expect(chart.depth('s$i'), depth);
        for (final child in below[i]!) {
          depths(child, depth + 1);
        }
      }

      enter(0, 0);
      depths(0, 0);
      expect(StateChart(Context(), chart).lastActions(), entered);
    }
  });

  test('initial states that form a cycle are refused', () {
    final chart = ChartDef.fromJson({
      'initial': 'a',
      'states': {
        'a': {'initial': 'b'},
        'b': {'parent': 'a', 'initial': 'a'},
      },
    });
    expect(() => StateChart(Context(), chart), throwsStateError);
  });

  test('view expressions', () {
    final random = Random(7);
    const signals = <String, Object?>{'n': 3, 't': ' é😀 ', 'f': false};
    Map<String, Object?> op(String name, List<Object?> args) =>
        {'op': name, 'args': args};
    late Object? Function(int depth) flag, number, string, any;
    flag = (depth) => depth == 0
        ? [
            true,
            op('ref', ['f'])
          ][random.nextInt(2)]
        : [
            () => op('eq', [any(depth - 1), any(depth - 1)]),
            () => op('call', ['not', flag(depth - 1)]),
            () => op('if', [flag(depth - 1), flag(0), flag(depth - 1)]),
          ][random.nextInt(3)]();
    number = (depth) => depth == 0
        ? [
            random.nextInt(9) - 4,
            op('ref', ['n'])
          ][random.nextInt(2)]
        : [
            () => op('call', [
                  'add',
                  for (var i = random.nextInt(3) + 1; i >= 0; i--)
                    number(depth - 1),
                ]),
            () => op('call', ['len', string(depth - 1)]),
          ][random.nextInt(2)]();
    string = (depth) => depth == 0
        ? [
            '',
            ' a ',
            op('ref', ['t']),
            op('lit', ['x'])
          ][random.nextInt(4)]
        : [
            () => op('concat',
                [for (var i = random.nextInt(4); i > 0; i--) any(depth - 1)]),
            () => op('trim', [any(depth - 1)]),
          ][random.nextInt(2)]();
    any = (depth) => [
          flag,
          number,
          string,
          (_) => null
        ][random.nextInt(4)](depth == 0 ? 0 : random.nextInt(depth + 1));

    for (var i = 0; i < 2000; i++) {
      final expr = op('concat', [any(4), any(4)]);
      final view = View.install({
        'id': 'v',
        'root': 'r',
        'signals': {
          for (final s in signals.entries) s.key: {'initial': s.value},
        },
        'nodes': {
          'r': {
            'role': 'button',
            'text': expr,
            'effects': {
              'activate': op('batch', [
                op('set', ['n', number(3)]),
                op('batch', [
                  op('set', [
                    't',
                    op('call', ['event'])
                  ]),
                ]),
              ]),
            },
          },
        },
      });
      expect(view.expressionsJson()['r.text'], _eval(expr, signals, null));
      final trace = view.dispatchJson('r', 'activate', 'sent');
      expect(trace.map((entry) => entry['signal']), ['n', 't']);
      expect(view.expressionsJson()['r.text'],
          _eval(expr, view.signalsJson(), null));
    }
  });

  test('frames', () {
    final random = Random(3);
    Object? value(int depth) => switch (random.nextInt(depth == 0 ? 3 : 5)) {
          0 => random.nextInt(128),
          1 => random.nextBool() ? null : random.nextBool(),
          2 => 'k' * random.nextInt(5),
          3 => [for (var i = random.nextInt(4); i > 0; i--) value(depth - 1)],
          _ => {
              for (var i = random.nextInt(4); i > 0; i--)
                'k$i': value(depth - 1),
            },
        };
    List<int> bytes(Object? value) => switch (value) {
          null => [0xc0],
          bool() => [value ? 0xc3 : 0xc2],
          int() => [value],
          String() => [0xa0 | value.length, ...value.codeUnits],
          List() => [0x90 | value.length, for (final v in value) ...bytes(v)],
          Map() => [
              0x80 | value.length,
              for (final e in value.entries) ...[
                ...bytes(e.key),
                ...bytes(e.value),
              ],
            ],
          _ => throw StateError('$value'),
        };
    for (var i = 0; i < 5000; i++) {
      final expected = value(5);
      final frame = bytes(expected);
      expect(msgpackToJson(frame), expected);
      expect(() => msgpackToJson(frame.sublist(0, frame.length - 1)),
          throwsA(anything));
    }
    expect(() => msgpackToJson([0x81, 0x90, 0x01]), throwsA(anything));
  });
}

int _add(int a, int b) => a + b;
