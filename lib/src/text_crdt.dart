/// Fugue/RGA-style free-text character CRDT.
///
/// Each character is an element with a unique [OpId] (counter, peer) and a
/// left-origin. Deletes are sticky tombstones carrying the delete op's own id.
/// Order is a pure deterministic function of the element set: pre-order DFS of
/// the origin tree, siblings sorted **descending** by [OpId] (most-recent
/// first). Merge is commutative, associative, idempotent; concurrent same-point
/// inserts keep both, ordered by peer tiebreak.
///
/// Mirrors `lazily-js/src/text-crdt.js` and `lazily-rs` `TextCrdt`. Conforms
/// to `lazily-spec` `conformance/collections/textcrdt_convergence.json` and
/// `textcrdt_delta_sync.json` (`#lztextsync`).
library;

import 'crdt_tree.dart';

/// A globally-unique operation identifier for a character CRDT op.
///
/// Ordered ascending by `(counter, peer)` so that later ops sort after earlier
/// ones from the same peer, and ties between peers break deterministically.
class OpId implements Comparable<OpId> {
  const OpId(this.counter, this.peer);

  final int counter;
  final int peer;

  @override
  @pragma('vm:prefer-inline')
  int compareTo(OpId other) {
    final c = counter.compareTo(other.counter);
    if (c != 0) return c;
    return peer.compareTo(other.peer);
  }

  /// Descending comparator (most-recent first).
  static int desc(OpId a, OpId b) => b.compareTo(a);

  @override
  bool operator ==(Object other) =>
      other is OpId && counter == other.counter && peer == other.peer;

  @override
  int get hashCode => Object.hash(counter, peer);

  @override
  String toString() => 'OpId($counter,$peer)';

  Map<String, dynamic> toWire() => {'counter': counter, 'peer': peer};

  static OpId fromWire(Object? v) {
    final m = v as Map<String, dynamic>;
    return OpId(m['counter'] as int, m['peer'] as int);
  }
}

/// Consecutive elements stored together: ids count up from [counter], each
/// element after the first has its predecessor as left-origin, and the run is
/// either live or deleted by ids that count up from [deleted].
class _Run {
  _Run(
    this.peer,
    this.counter,
    this.text,
    this.width,
    this.length,
    this.origin,
    this.deleted,
  );

  _Run.single(OpId id, String ch, OpId? origin, OpId? deleted)
      : this(id.peer, id.counter, ch, ch.length, 1, origin, deleted);

  final int peer;
  final int counter; // of the first element
  String text;
  final int width; // UTF-16 code units per element
  int length; // in elements
  final OpId? origin; // of the first element; null = document start
  OpId? deleted; // the first element's delete op id; null = live

  int get end => counter + length;
  OpId idAt(int i) => OpId(counter + i, peer);
  String chAt(int i) => text.substring(i * width, (i + 1) * width);
  OpId? originAt(int i) => i == 0 ? origin : idAt(i - 1);
  OpId? deletedAt(int i) =>
      deleted == null ? null : OpId(deleted!.counter + i, deleted!.peer);

  _Run slice(int from, int to) => _Run(
        peer,
        counter + from,
        text.substring(from * width, to * width),
        width,
        to - from,
        originAt(from),
        deletedAt(from),
      );

  void truncate(int to) {
    text = text.substring(0, to * width);
    length = to;
  }

  /// Whether [next] continues this run.
  bool canAppend(_Run next) =>
      next.peer == peer &&
      next.counter == end &&
      next.width == width &&
      next.origin == idAt(length - 1) &&
      next.deleted == null &&
      deleted == null;

  static int newestFirst(_Run a, _Run b) {
    final c = b.counter.compareTo(a.counter);
    return c != 0 ? c : b.peer.compareTo(a.peer);
  }
}

/// Characters typed in sequence by one peer, for [TextCrdt.fromDocumentOrder].
class TextRun {
  const TextRun(this.id, this.text, {this.deleted});

  /// Id of the first code point of [text]; the others count up from it.
  final OpId id;
  final String text;

  /// Id of the first code point's deletion; the others count up from it. Null
  /// when the run is live.
  final OpId? deleted;
}

/// A single text-CRDT operation in delta-sync wire form.
class TextOp {
  TextOp({required this.id, required this.ch, this.origin, this.deleted});

  final OpId id;
  final String ch;
  final OpId? origin;
  final OpId? deleted;

  Map<String, dynamic> toWire() => <String, dynamic>{
        'id': id.toWire(),
        'ch': ch,
        'origin': origin?.toWire(),
        'deleted': deleted?.toWire(),
      };

  static TextOp fromWire(Object? v) {
    final m = v as Map<String, dynamic>;
    return TextOp(
      id: OpId.fromWire(m['id']),
      ch: m['ch'] as String,
      origin: m['origin'] != null ? OpId.fromWire(m['origin']) : null,
      deleted: m['deleted'] != null ? OpId.fromWire(m['deleted']) : null,
    );
  }
}

/// A Fugue/RGA-style free-text character CRDT.
class TextCrdt implements CrdtTree<Map<int, int>, List<TextOp>, String> {
  TextCrdt(this._peer);
  final int _peer;
  int _counter = 0;

  // Each peer's runs, ascending by counter. Storage, lookups and ordering all
  // scale with the number of edits rather than the number of characters.
  final Map<int, List<_Run>> _runs = {};

  // Runs in document order, tombstones included, and the visible text. Null
  // when stale; rebuilt on the next read.
  List<_Run>? _orderCache;
  String? _textCache;

  /// The peer id of this replica.
  int get peer => _peer;

  /// Seed a new CRDT from [str] as if a single peer typed it sequentially.
  static TextCrdt fromStr(int peer, String str) {
    final crdt = TextCrdt(peer);
    crdt.insertStr(0, str);
    return crdt;
  }

  /// Rebuild a replica, owned by [peer], from a whole document's [runs] in
  /// document order, tombstones included.
  ///
  /// The order and the ids alone fix every left-origin. An element sorts after
  /// its origin and siblings are newest-first, so the origin is the nearest
  /// ancestor-or-self of the preceding element with a smaller id.
  factory TextCrdt.fromDocumentOrder(int peer, Iterable<TextRun> runs) {
    final crdt = TextCrdt(peer);
    final order = <_Run>[];
    // The preceding element's ancestor chain: the first `depth` elements of
    // each run on the path.
    final path = <(_Run, int)>[];
    for (final run in runs) {
      final id = run.id;
      while (path.isNotEmpty && path.last.$1.idAt(0).compareTo(id) > 0) {
        path.removeLast();
      }
      OpId? origin;
      if (path.isNotEmpty) {
        final (parent, depth) = path.removeLast();
        final older =
            id.counter - parent.counter + (parent.peer < id.peer ? 1 : 0);
        final kept = older < depth ? older : depth;
        path.add((parent, kept));
        origin = parent.idAt(kept - 1);
      }
      for (final part in _chain(id, run.text, origin, run.deleted)) {
        order.add(part);
        path.add((part, part.length));
        (crdt._runs[part.peer] ??= []).add(part);
        crdt._observe(part);
      }
    }
    for (final list in crdt._runs.values) {
      list.sort((a, b) => a.counter.compareTo(b.counter));
    }
    crdt._orderCache = order;
    return crdt;
  }

  OpId _nextId() {
    _counter++;
    return OpId(_counter, _peer);
  }

  void _observe(_Run run) {
    final deleted = run.deleted;
    if (run.end > _counter + 1) _counter = run.end - 1;
    if (deleted != null && deleted.counter + run.length > _counter + 1) {
      _counter = deleted.counter + run.length - 1;
    }
  }

  /// Index in [list] of the first run that ends after [counter].
  static int _search(List<_Run> list, int counter) {
    var low = 0, high = list.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (list[mid].end <= counter) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  /// Split [run] so that its first [at] elements stand alone. Returns the rest.
  _Run _splitRun(_Run run, int at) {
    final rest = run.slice(at, run.length);
    run.truncate(at);
    final list = _runs[run.peer]!;
    list.insert(_search(list, run.counter) + 1, rest);
    return rest;
  }

  /// Make every left-origin the last element of its run, so that a run's
  /// inner elements have no other children.
  void _splitAtOrigins() {
    final origins = [
      for (final list in _runs.values)
        for (final run in list)
          if (run.origin != null) run.origin!,
    ];
    for (final origin in origins) {
      final list = _runs[origin.peer];
      if (list == null) continue;
      final index = _search(list, origin.counter);
      if (index == list.length || list[index].counter > origin.counter)
        continue;
      final at = origin.counter - list[index].counter + 1;
      if (at < list[index].length) _splitRun(list[index], at);
    }
  }

  /// All runs in document order (pre-order DFS of the origin tree, siblings
  /// descending by OpId).
  List<_Run> _order() {
    final cached = _orderCache;
    if (cached != null) return cached;
    _splitAtOrigins();
    final byOrigin = <(int, int)?, List<_Run>>{};
    for (final list in _runs.values) {
      for (final run in list) {
        final o = run.origin;
        (byOrigin[o == null ? null : (o.counter, o.peer)] ??= []).add(run);
      }
    }
    for (final siblings in byOrigin.values) {
      if (siblings.length > 1) siblings.sort(_Run.newestFirst);
    }
    // Iterative: the origin tree can be as deep as the document has edits.
    // Siblings are pushed in reverse so the first one is visited next.
    final out = <_Run>[];
    final stack = <_Run>[...?byOrigin[null]?.reversed];
    while (stack.isNotEmpty) {
      final run = stack.removeLast();
      out.add(run);
      final children = byOrigin[(run.end - 1, run.peer)];
      if (children != null) stack.addAll(children.reversed);
    }
    return _orderCache = out;
  }

  /// Position in [_order] and offset in that run of the visible [index], or
  /// null when it is out of range.
  (int, int)? _locate(int index) {
    final order = _order();
    for (var i = 0; i < order.length; i++) {
      final run = order[i];
      if (run.deleted != null) continue;
      if (index < run.length) return (i, index);
      index -= run.length;
    }
    return null;
  }

  /// [str] as one origin chain from [id], in runs of equally wide code points.
  static List<_Run> _chain(OpId id, String str, OpId? origin, OpId? deleted) {
    final out = <_Run>[];
    var start = 0, end = 0, done = 0;
    void close(int width) {
      final length = (end - start) ~/ width;
      out.add(
        _Run(
          id.peer,
          id.counter + done,
          str.substring(start, end),
          width,
          length,
          done == 0 ? origin : OpId(id.counter + done - 1, id.peer),
          deleted == null ? null : OpId(deleted.counter + done, deleted.peer),
        ),
      );
      done += length;
      start = end;
    }

    var width = 1;
    while (end < str.length) {
      final wide = _isPair(str, end) ? 2 : 1;
      if (wide != width && end > start) close(width);
      width = wide;
      end += wide;
    }
    if (end > start) close(width);
    return out;
  }

  static bool _isPair(String s, int i) =>
      s.codeUnitAt(i) & 0xFC00 == 0xD800 &&
      i + 1 < s.length &&
      s.codeUnitAt(i + 1) & 0xFC00 == 0xDC00;

  /// Group [ops] into runs, whatever order they arrive in.
  static List<_Run> _coalesce(List<TextOp> ops) {
    final sorted = List.of(ops)
      ..sort((a, b) {
        final c = a.id.peer.compareTo(b.id.peer);
        return c != 0 ? c : a.id.counter.compareTo(b.id.counter);
      });
    final out = <_Run>[];
    for (var i = 0; i < sorted.length;) {
      final first = sorted[i];
      final run = _Run.single(first.id, first.ch, first.origin, first.deleted);
      final text = StringBuffer(first.ch);
      for (i++; i < sorted.length; i++) {
        final op = sorted[i];
        if (op.ch.length != run.width ||
            op.id != run.idAt(run.length) ||
            op.origin != run.idAt(run.length - 1) ||
            op.deleted != run.deletedAt(run.length)) {
          break;
        }
        text.write(op.ch);
        run.length++;
      }
      out.add(run..text = text.toString());
    }
    return out;
  }

  /// Insert a single character [ch] at the visible [index].
  void insert(int index, String ch) =>
      _insert(index, (id, origin) => [_Run.single(id, ch, origin, null)]);

  /// Insert a multi-character [str] at the visible [index] with origin chaining
  /// (#lztextinsertchain): char i+1's left-origin is char i's just-minted OpId.
  /// Concurrent inserts at the same point still sort by peer tiebreak (standard
  /// CRDT convergence).
  void insertStr(int index, String str) {
    if (str.isEmpty) return;
    _insert(index, (id, origin) => _chain(id, str, origin, null));
  }

  void _insert(int index, List<_Run> Function(OpId id, OpId? origin) build) {
    RangeError.checkNotNegative(index, 'index');
    final order = _order();
    OpId? origin;
    var position = 0;
    // An index past the end has no left neighbour and anchors at the start.
    final left = index == 0 ? null : _locate(index - 1);
    if (left != null) {
      final (at, offset) = left;
      final run = order[at];
      origin = run.idAt(offset);
      position = at + 1;
      if (offset + 1 < run.length) {
        order.insert(position, _splitRun(run, offset + 1));
      }
    }
    // A new id is the greatest so far, so it is its origin's first child.
    final added = build(_nextId(), origin);
    final list = _runs[_peer] ??= [];
    for (final run in added) {
      _observe(run);
      final last = position == 0 ? null : order[position - 1];
      if (last != null && last.canAppend(run)) {
        last
          ..text += run.text
          ..length += run.length;
      } else {
        list.add(run);
        order.insert(position++, run);
      }
    }
    _textCache = null;
  }

  /// Delete the visible character at [index]. No-op if out of range.
  void delete(int index) {
    if (index < 0) return;
    final found = _locate(index);
    if (found == null) return;
    final order = _order();
    var (at, offset) = found;
    if (offset > 0) order.insert(++at, _splitRun(order[at - 1], offset));
    final run = order[at];
    if (run.length > 1) order.insert(at + 1, _splitRun(run, 1));
    run.deleted = _nextId();
    _textCache = null;
  }

  /// The visible text.
  @override
  String text() {
    final cached = _textCache;
    if (cached != null) return cached;
    final sb = StringBuffer();
    for (final run in _order()) {
      if (run.deleted == null) sb.write(run.text);
    }
    return _textCache = sb.toString();
  }

  int _count({required bool deleted}) {
    var n = 0;
    for (final list in _runs.values) {
      for (final run in list) {
        if ((run.deleted != null) == deleted) n += run.length;
      }
    }
    return n;
  }

  /// Count of live (non-deleted) elements (#lzcrdtlenfold).
  int len() => _count(deleted: false);

  /// Whether there are no live elements (snake_case to match lazily-rs).
  bool get is_empty => len() == 0;

  /// Idiomatic Dart alias for [is_empty].
  bool get isEmpty => is_empty;

  /// Count of tombstoned (deleted) elements (#lzcrdtlenfold).
  int tombstoneCount() => _count(deleted: true);

  /// The current clock position.
  OpId clock() => OpId(_counter, _peer);

  /// Deep-copy this replica with a new [peer], adopting the same element set
  /// and copying the counter so future ops don't collide with prior ones.
  TextCrdt fork(int peer) {
    final copy = TextCrdt(peer).._counter = _counter;
    _runs.forEach((owner, list) {
      copy._runs[owner] = [for (final run in list) run.slice(0, run.length)];
    });
    return copy;
  }

  /// Deep-copy with the same peer.
  TextCrdt clone() => fork(_peer);

  /// State-based merge. Returns whether the visible text changed.
  bool merge(TextCrdt other) => _mergeAll(other._runs.values.expand((l) => l));

  /// The visible lossless-tree value.
  @override
  String value() => text();

  /// Join [other] through the identity-preserving delta path.
  @override
  bool mergeFrom(CrdtTree<Map<int, int>, List<TextOp>, String> other) =>
      applyDelta(other.deltaSince(versionVector()));

  bool _mergeAll(Iterable<_Run> incoming) {
    final before = text();
    var anyChange = false;
    for (final run in incoming) {
      if (_mergeRun(run)) anyChange = true;
    }
    if (!anyChange) return false;
    _orderCache = null;
    _textCache = null;
    return text() != before;
  }

  /// Add the elements of [run] that are new and join the deletes of the rest.
  bool _mergeRun(_Run run) {
    _observe(run);
    final list = _runs[run.peer] ??= [];
    var changed = false;
    var at = 0;
    while (at < run.length) {
      final counter = run.counter + at;
      final index = _search(list, counter);
      final next = index < list.length ? list[index] : null;
      if (next == null || next.counter > counter) {
        final to = next == null || next.counter >= run.end
            ? run.length
            : next.counter - run.counter;
        list.insert(index, run.slice(at, to));
        changed = true;
        at = to;
        continue;
      }
      final to = next.end < run.end ? next.end - run.counter : run.length;
      final deleted = run.deletedAt(at);
      final offset = counter - next.counter;
      final existing = next.deletedAt(offset);
      // Concurrent deletes → smaller delete id wins (sticky on both). Both
      // sides count up together, so the first element decides for all.
      if (deleted != null &&
          (existing == null || deleted.compareTo(existing) < 0)) {
        final hit = offset == 0 ? next : _splitRun(next, offset);
        if (to - at < hit.length) _splitRun(hit, to - at);
        hit.deleted = deleted;
        changed = true;
      }
      at = to;
    }
    return changed;
  }

  /// GC stable tombstones. An element is collectable when it is deleted, the
  /// caller confirms its delete is stable, AND nothing references it as a
  /// left-origin. Returns the number removed.
  int gcWith(bool Function(OpId deleteOpId) isStable) {
    _splitAtOrigins();
    _orderCache = null;
    // Only a run's last element can be an origin or be unreferenced. Collecting
    // a whole run can free the last element of the run it followed.
    final followers = <(int, int), int>{};
    final byEnd = <(int, int), _Run>{};
    for (final list in _runs.values) {
      for (final run in list) {
        byEnd[(run.end - 1, run.peer)] = run;
        final origin = run.origin;
        if (origin == null) continue;
        final key = (origin.counter, origin.peer);
        followers[key] = (followers[key] ?? 0) + 1;
      }
    }
    final free = [
      for (final entry in byEnd.entries)
        if (!followers.containsKey(entry.key)) entry.value,
    ];
    var removed = 0;
    while (free.isNotEmpty) {
      final run = free.removeLast();
      if (run.deleted == null) continue;
      var kept = run.length;
      while (kept > 0 && isStable(run.deletedAt(kept - 1)!)) {
        kept--;
      }
      if (kept == run.length) continue;
      removed += run.length - kept;
      run.truncate(kept);
      final origin = run.origin;
      if (kept > 0 || origin == null) continue;
      final key = (origin.counter, origin.peer);
      final left = followers[key]! - 1;
      followers[key] = left;
      final before = byEnd[key];
      if (left == 0 && before != null) free.add(before);
    }
    for (final list in _runs.values) {
      list.removeWhere((run) => run.length == 0);
    }
    return removed;
  }

  // --- Delta sync (#lztextsync) ---

  /// Version vector: `{peer → max counter}` over both insert ids and tombstone
  /// delete ids. Absent peer = 0.
  @override
  Map<int, int> versionVector() {
    final vv = <int, int>{};
    void bump(int peer, int counter) {
      if (counter > (vv[peer] ?? 0)) vv[peer] = counter;
    }

    for (final list in _runs.values) {
      for (final run in list) {
        bump(run.peer, run.end - 1);
        final deleted = run.deleted;
        if (deleted != null) {
          bump(deleted.peer, deleted.counter + run.length - 1);
        }
      }
    }
    return vv;
  }

  /// Elements whose insert id or tombstone delete id is newer than [theirVv].
  /// A whole-state snapshot is `deltaSince({})`.
  @override
  List<TextOp> deltaSince(Map<int, int> theirVv) {
    final out = <TextOp>[];
    for (final list in _runs.values) {
      for (final run in list) {
        // Ids count up, so the new inserts, and the new deletes, are a suffix.
        var from = (theirVv[run.peer] ?? 0) + 1 - run.counter;
        final deleted = run.deleted;
        if (deleted != null) {
          final fromDelete = (theirVv[deleted.peer] ?? 0) + 1 - deleted.counter;
          if (fromDelete < from) from = fromDelete;
        }
        for (var i = from < 0 ? 0 : from; i < run.length; i++) {
          out.add(
            TextOp(
              id: run.idAt(i),
              ch: run.chAt(i),
              origin: run.originAt(i),
              deleted: run.deletedAt(i),
            ),
          );
        }
      }
    }
    return out;
  }

  /// Apply a delta. Same commutative/associative/idempotent algebra as [merge].
  /// Returns whether the visible text changed.
  @override
  bool applyDelta(List<TextOp> ops) => _mergeAll(_coalesce(ops));
}
