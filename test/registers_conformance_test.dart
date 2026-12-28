import 'dart:convert';

import 'package:lazily/lazily.dart';
import 'package:test/test.dart';

import 'conformance_manifest.dart';

/// Replays `collections/registers_convergence.json`: LWW, MV and PnCounter.
void main() {
  group('Registers convergence', () {
    final fixture = attributeFixture(jsonDecode(
            specReadFixture('collections/registers_convergence.json')))
        as Map<String, dynamic>;
    for (final scenario in scenariosOf(fixture)) {
      test(scenario['name'] as String, () => _play(scenario));
    }
  });

  group('MvRegister', () {
    test('a replaced value does not return from a replica that still has it',
        () {
      final a = MvRegister<String>()..write('old', const HlcStamp(1, 0, 1));
      final b = a.copy();
      a.write('new', const HlcStamp(2, 0, 1), a.observedStamps);
      expect(a.merge(b), isFalse);
      expect(a.values, ['new']);
      expect(b.merge(a), isTrue);
      expect(b.values, ['new']);
      expect(b.merge(a), isFalse);
    });

    test('a write keeps the values it did not observe', () {
      final register = MvRegister<String>()
        ..write('a', const HlcStamp(1, 0, 1))
        ..write('b', const HlcStamp(1, 0, 2))
        ..write('c', const HlcStamp(2, 0, 1), {const HlcStamp(1, 0, 1)});
      expect(register.values, unorderedEquals(['b', 'c']));
    });
  });
}

/// One register of the kind that a scenario names.
abstract class _Replica {
  _Replica fork(int peer);

  void apply(Map<String, dynamic> step);

  /// Returns whether the observed value changed.
  bool merge(covariant _Replica other);

  Object? get value;
}

class _Lww extends _Replica {
  _Lww(this.register);

  final LwwRegister<String> register;

  @override
  _Lww fork(int peer) => _Lww(register.copy());

  @override
  void apply(Map<String, dynamic> step) => switch (step['op']) {
        'set' => register.set(step['value'] as String, _stamp(step)),
        final op => fail('lww: unknown op `$op`'),
      };

  @override
  bool merge(_Lww other) => register.mergeFrom(other.register);

  @override
  String get value => register.value;
}

class _Mv extends _Replica {
  _Mv(this.register);

  final MvRegister<String> register;

  @override
  _Mv fork(int peer) => _Mv(register.copy());

  @override
  void apply(Map<String, dynamic> step) {
    if (step['op'] != 'set') fail('mv: unknown op `${step['op']}`');
    // The fixture gives no time: a write comes after all that it observed.
    final observed = register.observedStamps;
    final wall = observed.fold(0, (t, s) => s.wallTime > t ? s.wallTime : t);
    final stamp = HlcStamp(wall + 1, 0, step['peer'] as int);
    register.write(step['value'] as String, stamp, observed);
  }

  @override
  bool merge(_Mv other) => register.merge(other.register);

  @override
  List<String> get value => register.values;
}

class _Counter extends _Replica {
  _Counter(this.counter);

  final PnCounter counter;

  @override
  _Counter fork(int peer) => _Counter(counter.fork(peer));

  @override
  void apply(Map<String, dynamic> step) {
    expect(step['peer'], counter.peer, reason: 'a replica counts as its peer');
    final amount = step['amount'] as int;
    switch (step['op']) {
      case 'incr':
        counter.increment(amount);
      case 'decr':
        counter.decrement(amount);
      case final op:
        fail('pncounter: unknown op `$op`');
    }
  }

  @override
  bool merge(_Counter other) => counter.merge(other.counter);

  @override
  int get value => counter.value;
}

HlcStamp _stamp(Map<String, dynamic> at) =>
    HlcStamp(at['wall'] as int, at['logical'] as int, at['peer'] as int);

void _play(Map<String, dynamic> scenario) {
  final seed = scenario['seed'] as Map<String, dynamic>;
  final replicas = <String, _Replica>{
    'a': switch (scenario['register']) {
      'lww' => _Lww(LwwRegister(seed['value'] as String, _stamp(seed))),
      'mv' => _Mv(MvRegister()),
      'pncounter' => _Counter(PnCounter(seed['peer'] as int)),
      final kind => fail('unknown register `$kind`'),
    },
  };

  bool? changed;
  for (final step in (scenario['steps'] as List).cast<Map<String, dynamic>>()) {
    if (step case {'fork': final String name, 'peer': final int peer}) {
      replicas[name] = replicas['a']!.fork(peer);
    } else if (step
        case {
          'merge': {'into': final String into, 'from': final String from}
        }) {
      changed = replicas[into]!.merge(replicas[from]!);
    } else if (step case {'on': final String on, 'op': _}) {
      replicas[on]!.apply(step);
    } else {
      fail('unrecognised step shape ${step.keys.toList()}');
    }
  }

  final want = assertionsOf(scenario['expect']);
  void onEach(
          String key, void Function(_Replica replica, dynamic want) check) =>
      assertKeysOfIfPresent(want, key, replicas.keys,
          (name, want) => check(replicas[name]!, want));

  onEach('value_on', (replica, want) => expect(replica.value, want));
  onEach('values_on',
      (replica, want) => expect(replica.value, unorderedEquals(want as List)));
  if (want.containsKey('stamp_on')) {
    final stamps = subKeyOf(want, 'stamp_on', replicas.keys);
    for (final name in stamps.keys.toList()) {
      final stamp = (replicas[name]! as _Lww).register.stamp;
      assertKeyDeep(stamps, name, {
        'wall': stamp.wallTime,
        'logical': stamp.logical,
        'peer': stamp.peer,
      });
    }
  }
  assertKeyIfPresent(want, 'changed', (v) => expect(changed, v));
}
