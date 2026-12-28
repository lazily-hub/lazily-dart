/// CRDT register primitives: MV register, PN counter, CellCrdt.
///
/// The LWW register lives in `package:lazily/src/seq_crdt.dart` (`LwwRegister`).
/// This module adds the multi-value register, the positive-negative counter,
/// and the reactive-cell-backed CRDT bridge.
///
/// Mirrors `lazily-rs/src/registers.rs`. Conforms to `lazily-spec`
/// `protocol.md § Distributed` + `cell-model.md`.
library;

import 'core.dart';
import 'seq_crdt.dart';

/// A multi-value register: concurrent writes are all kept, and a write replaces
/// the values it observed.
///
/// The stamps of one peer must increase from write to write, as [Hlc] ensures.
class MvRegister<V> {
  MvRegister();

  final Map<HlcStamp, V> _live = {};

  /// The greatest stamp per peer that this replica has held, live or replaced.
  /// It tells a value that was replaced here from one that is new.
  final Map<int, HlcStamp> _seen = {};

  bool _hasSeen(HlcStamp stamp) {
    final seen = _seen[stamp.peer];
    return seen != null && seen.compareTo(stamp) >= 0;
  }

  void _see(HlcStamp stamp) {
    if (!_hasSeen(stamp)) _seen[stamp.peer] = stamp;
  }

  /// The current visible values (concurrent writes = multiple; causal write = one).
  List<V> get values => List.unmodifiable(_live.values);

  /// Write a new value with [stamp], replacing the values whose stamps are in
  /// [observedStamps]. The others were written concurrently and stay.
  void write(V value, HlcStamp stamp, [Set<HlcStamp>? observedStamps]) {
    if (observedStamps != null) {
      _live.removeWhere((held, _) => observedStamps.contains(held));
    }
    _live[stamp] = value;
    _see(stamp);
  }

  /// Merge from another MV register. A value that either side has replaced is
  /// dropped. Returns whether the values held here changed.
  bool merge(MvRegister<V> other) {
    final before = _live.length;
    _live.removeWhere(
        (stamp, _) => other._hasSeen(stamp) && !other._live.containsKey(stamp));
    var changed = _live.length != before;
    for (final MapEntry(key: stamp, :value) in other._live.entries) {
      if (_hasSeen(stamp)) continue;
      _live[stamp] = value;
      changed = true;
    }
    other._seen.values.forEach(_see);
    return changed;
  }

  /// The stamps of the current values: what a write that replaces them observed.
  Set<HlcStamp> get observedStamps => Set.unmodifiable(_live.keys.toSet());

  MvRegister<V> copy() => MvRegister<V>()
    .._live.addAll(_live)
    .._seen.addAll(_seen);
}

/// A positive-negative counter (state-based CvRDT).
class PnCounter {
  PnCounter(this._peer);
  final int _peer;
  final Map<int, int> _positive = {};
  final Map<int, int> _negative = {};

  int get peer => _peer;

  /// Increment the positive counter for [_peer] by [amount] (default 1).
  void increment([int amount = 1]) {
    _positive[_peer] = (_positive[_peer] ?? 0) + amount;
  }

  /// Increment the negative counter for [_peer] by [amount] (default 1).
  void decrement([int amount = 1]) {
    _negative[_peer] = (_negative[_peer] ?? 0) + amount;
  }

  /// The current value.
  int get value {
    var sum = 0;
    for (final v in _positive.values) {
      sum += v;
    }
    for (final v in _negative.values) {
      sum -= v;
    }
    return sum;
  }

  /// Merge from another PN counter (component-wise max). Returns whether the
  /// value changed.
  bool merge(PnCounter other) {
    final before = value;
    for (final (mine, theirs) in [
      (_positive, other._positive),
      (_negative, other._negative),
    ]) {
      theirs.forEach((peer, tally) {
        if (tally > (mine[peer] ?? 0)) mine[peer] = tally;
      });
    }
    return value != before;
  }

  Map<String, dynamic> toWire() => {
        'positive': _positive.map((k, v) => MapEntry(k.toString(), v)),
        'negative': _negative.map((k, v) => MapEntry(k.toString(), v)),
      };

  PnCounter copy() => fork(_peer);

  /// A copy that counts under its own [peer]: two replicas that count under one
  /// peer lose tallies when they merge.
  PnCounter fork(int peer) => PnCounter(peer)
    .._positive.addAll(_positive)
    .._negative.addAll(_negative);
}

/// A reactive cell whose value is resolved by merging concurrent writes from
/// multiple writers. Backed by a [Cell] and a merge function.
///
/// This is the "CellCrdt" — a single-writer/multi-write cell whose value is
/// the result of merging all observed writes. The merge function is pluggable
/// (LWW, MV, or custom).
class CellCrdt<T> {
  CellCrdt(this.ctx, T initial, this._merge) : _cell = Source<T>(ctx, initial);

  final Context ctx;
  final Source<T> _cell;
  final T Function(T current, T incoming) _merge;

  /// The current merged value (reactive read).
  T get value => _cell.value;

  /// Merge an incoming write into the current value.
  void write(T incoming) {
    _cell.value = _merge(_cell.peek, incoming);
  }

  /// The underlying cell.
  Source<T> get cell => _cell;
}
