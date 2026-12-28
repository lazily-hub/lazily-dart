/// JSON text for wire values that carry a full `u64` (`#lzdartshm`).
///
/// A blob checksum is an FNV-1a-64, so half of all checksums are above
/// 2^63 - 1. `jsonDecode` reads such a number as a rounded `double`, and
/// `jsonEncode` cannot write one from any type. In a decoded wire value it is a
/// [BigInt], which only the `checksum` of a `ShmBlobRef` accepts.
library;

import 'dart:convert';

import 'int_width.dart';

/// `"checksum":` cannot occur inside a JSON string, where its quotes would be
/// escaped, so these match nothing but the field.
final RegExp _written = RegExp(r'"checksum":"([0-9]+)"');
final RegExp _read = RegExp(r'"checksum"\s*:\s*(-?[0-9][0-9.eE+-]*)');
final RegExp _wide = RegExp(r'"checksum"\s*:\s*[0-9]{19}');

/// `jsonEncode(value)`, with each [BigInt] checksum written as a number.
String encodeWireJson(Object? value) {
  var wide = 0;
  final text = jsonEncode(value, toEncodable: (object) {
    if (object is! BigInt) return (object as dynamic).toJson();
    wide++;
    return object.toString();
  });
  if (wide == 0) return text;
  final result = text.replaceAllMapped(_written, (match) {
    wide--;
    return '"checksum":${match[1]}';
  });
  if (wide != 0) {
    throw ArgumentError('only a checksum may be a BigInt in a wire value');
  }
  return result;
}

/// `jsonDecode(text)`, with each checksum above 2^63 - 1 as a [BigInt].
///
/// On a JavaScript target this is `jsonDecode`: a value that `int` cannot hold
/// there is refused by the field that reads it.
Object? decodeWireJson(String text) {
  if (intsAreDoubles || !_wide.hasMatch(text)) return jsonDecode(text);
  final numbers = _read.allMatches(text).iterator;
  return jsonDecode(text, reviver: (key, value) {
    // Numbers are revived in the order of the text.
    if (key != 'checksum' || value is! num || !numbers.moveNext()) return value;
    final digits = numbers.current[1]!;
    final exact = BigInt.tryParse(digits);
    // A key written with escapes is not in [numbers]. The comparison keeps the
    // rounded value then, which the field refuses.
    if (value is int || exact == null || double.parse(digits) != value) {
      return value;
    }
    return exact;
  });
}
