import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:lazily/lazily.dart';
import 'package:test/test.dart';

/// The replay encoder takes values of any depth, and its bytes are those of the
/// plain recursive definition in [_reference].

final class _Form implements ReplayEncodable {
  _Form(this.replayCanonicalForm);

  @override
  Object? replayCanonicalForm;
}

/// Every form is a new object, so no object ever repeats.
final class _Endless implements ReplayEncodable {
  @override
  Object? get replayCanonicalForm => _Endless();
}

enum _Colour { red, green }

final class _Observed implements ReplayGraph {
  _Observed(this.value);

  final Object? value;

  @override
  void apply(ReplayEvent event) {}

  @override
  Map<String, Object?> observe() => {'v': value};
}

List<int> _framed(String tag, List<int> body) =>
    [...ascii.encode('$tag${body.length}:'), ...body];

int _byBytes(List<int> a, List<int> b) {
  for (var i = 0; i < min(a.length, b.length); i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

/// The encoding as it is documented, one call per level.
List<int> _reference(Object? value) {
  List<int> joined(Iterable<List<int>> parts) =>
      [for (final part in parts) ...part];
  return switch (value) {
    null => _framed('n', const []),
    bool() => _framed('b', ascii.encode(value ? '1' : '0')),
    int() || BigInt() => _framed('i', ascii.encode('$value')),
    double() => _framed(
        'f', (ByteData(8)..setFloat64(0, value)).buffer.asUint8List().toList()),
    String() => _framed('s', utf8.encode(value)),
    Uint8List() => _framed('y', value),
    _Form(:final replayCanonicalForm) =>
      _framed('v', _reference(replayCanonicalForm)),
    Enum() => _framed('e', [
        ..._framed('s', utf8.encode('${value.runtimeType}')),
        ..._framed('s', utf8.encode(value.name)),
      ]),
    Map() => _framed(
        'm',
        joined([
          for (final MapEntry(:key, :value) in value.entries)
            [..._reference(key), ..._reference(value)],
        ]..sort(_byBytes))),
    Set() => _framed('t',
        joined([for (final item in value) _reference(item)]..sort(_byBytes))),
    Iterable() =>
      _framed('l', joined([for (final item in value) _reference(item)])),
    _ => throw StateError('no reference for $value'),
  };
}

Object? _random(Random random, int depth) {
  final kind = random.nextInt(depth == 0 ? 8 : 13);
  List<Object?> items() =>
      [for (var i = random.nextInt(5); i > 0; i--) _random(random, depth - 1)];
  return switch (kind) {
    0 => null,
    1 => random.nextBool(),
    2 => random.nextInt(300) - 150,
    3 => BigInt.from(random.nextInt(3)) << 70,
    4 => const [0.0, -0.0, 1.5, double.nan][random.nextInt(4)],
    5 => 'aé:s1😀'.substring(0, random.nextInt(6)),
    6 => Uint8List.fromList([for (var i = random.nextInt(4); i > 0; i--) i]),
    7 => _Colour.values[random.nextInt(2)],
    8 => items(),
    9 => items().toSet(),
    10 => {for (final item in items()) item: _random(random, depth - 1)},
    11 => items().map((item) => item),
    _ => _Form(_random(random, depth - 1)),
  };
}

void main() {
  test('random values have the documented bytes', () {
    final random = Random(20261228);
    for (var i = 0; i < 4000; i++) {
      final value = _random(random, i % 7);
      expect(canonicalBytes(value), _reference(value), reason: 'value $i');
    }
  });

  test('a buffer that an iterable uses again is read each time', () {
    final buffer = Uint8List(1);
    final values = [1, 2].map((n) => buffer..[0] = n);
    expect(
        canonicalBytes(values),
        _reference([
          Uint8List.fromList([1]),
          Uint8List.fromList([2]),
        ]));
  });

  group('nested values', () {
    // How each container frames an inner frame.
    final wraps = <String, (Object? Function(Object?), String, String, String)>{
      'lists': ((v) => [v], 'l', '', ''),
      'sets': ((v) => {v}, 't', '', ''),
      'map values': ((v) => {'k': v}, 'm', 's1:k', ''),
      'map keys': ((v) => {v: 1}, 'm', '', 'i1:1'),
      'encodable forms': (_Form.new, 'v', '', ''),
      // The two members sort, which compares the deep one.
      'sets of two': ((v) => {v, 0}, 't', 'i1:0', ''),
    };
    for (final depth in [65, 20000, 200000]) {
      wraps.forEach((name, wrap) {
        test('$depth $name', () {
          final (build, tag, before, after) = wrap;
          Object? value = 7;
          var length = 'i1:7'.length;
          final heads = <String>[];
          for (var i = 0; i < depth; i++) {
            value = build(value);
            final body = length + before.length + after.length;
            heads.add('$tag$body:$before');
            length = body + '$tag$body:'.length;
          }
          final want = '${heads.reversed.join()}i1:7${after * depth}'.codeUnits;
          final got = canonicalBytes(value);
          expect(got.length, want.length);
          expect(_byBytes(got, want), 0);

          final log = ReplayLog.fromRecords([('e', value)]);
          final harness = ReplayHarness(() => _Observed(value));
          expect(harness.check(log, harness.record(log)), isEmpty);
        });
      });
    }

    test('two deep members that differ at the bottom sort', () {
      List<Object?> deep(int leaf) {
        var value = <Object?>[leaf];
        for (var i = 0; i < 200000; i++) {
          value = [value];
        }
        return value;
      }

      expect(
          canonicalDigest({deep(1), deep(2)}) ==
              canonicalDigest({deep(2), deep(1)}),
          isTrue);
    });
  });

  group('a value without an end is refused', () {
    void refused(String name, Object? value, String at) => test(name, () {
          expect(
              () => canonicalBytes(value),
              throwsA(isA<ReplayEncodingError>().having(
                  (error) => error.message, 'message', startsWith(at))));
        });

    final list = <Object?>[1];
    list.add([list]);
    refused('a list', list, r'$[1][0]: ');
    final map = <Object?, Object?>{};
    map['a'] = map;
    refused('a map', map, r'$[a]: ');
    final form = _Form(null);
    form.replayCanonicalForm = {form};
    refused('a form', form, r'$.replayCanonicalForm{}: ');
    refused('new forms for ever', _Endless(), r'$.replayCanonicalForm');

    test('but one object may occur twice', () {
      final shared = [1];
      expect(canonicalBytes([shared, shared]), _reference([shared, shared]));
    });
  });

  test('errors about deep values stay short', () {
    Object? key = 1;
    for (var i = 0; i < 200000; i++) {
      key = [key];
    }
    Object? value = Object();
    for (var i = 0; i < 200000; i++) {
      value = [value];
    }
    expect(
        () => canonicalBytes({key: value}),
        throwsA(isA<ReplayEncodingError>().having(
            (error) => error.message,
            'message',
            allOf(contains('nested deeper'), hasLength(lessThan(2000))))));

    expect('${ReplayEvent(seq: 0, name: 'e', payload: key)}',
        contains('nested deeper'));
    expect('${ReplayEvent(seq: 0, name: 'e', payload: const [1, 'a'])}',
        'ReplayEvent(seq: 0, name: e, payload: [1, a])');

    final log = ReplayLog.fromRecords([('e', 1)]);
    final expected = ReplayHarness(() => _Observed(1)).record(log);
    final found = ReplayHarness(() => _Observed(key)).check(log, expected);
    expect(found.first.preview, contains('nested deeper'));
  });
}
