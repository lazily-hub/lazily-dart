import 'package:lazily/lazily.dart';
import 'package:test/test.dart';

void main() {
  // Sequential text is one origin chain, so tree depth equals text length.
  test('long sequential text bootstraps, edits, and converges', () {
    final text = 'abcdefghij' * 30000;
    final home = TextCrdt.fromStr(1, text);
    final phone = TextCrdt(2)..applyDelta(home.deltaSince({}));
    expect(phone.text() == text, isTrue);

    final base = phone.versionVector();
    phone.insertStr(150000, 'phone');
    phone.delete(0);
    home.insertStr(text.length, 'home');
    home.applyDelta(phone.deltaSince(base));
    phone.applyDelta(home.deltaSince(base));

    final expected =
        '${text.substring(1, 150000)}phone${text.substring(150000)}home';
    expect(home.text() == expected, isTrue);
    expect(phone.text() == expected, isTrue);
  });

  test('sibling subtrees keep descending pre-order', () {
    final a = TextCrdt.fromStr(1, 'xy');
    final b = a.fork(2);
    final c = a.fork(3);
    b.insertStr(1, 'BB');
    c.insertStr(1, 'CC');
    a.merge(b);
    a.merge(c);
    // Same counters, so the higher peer sorts first; 'y' is the oldest sibling.
    expect(a.text(), 'xCCBBy');
  });
}
