/// Memoized semantic tree — a reactive, incrementally-memoized fold tree.
///
/// One guarded [Computed] per node folds `(node value, [child derived values])`.
/// Editing one node recomputes only its **ancestor chain**; a sibling subtree's
/// derived slot stays cached. A node edit that does not change the folded value
/// does not re-run a downstream consumer (the [Computed] equality guard).
///
/// Composes over a reactive [Context]. Mirrors `lazily-js/src/sem-tree.js`.
/// Conforms to `lazily-spec` `conformance/collections/semtree_incremental.json`.
library;

import 'core.dart';

/// A node spec for building a [SemTree].
class TreeNodeSpec {
  TreeNodeSpec({
    required this.id,
    required this.value,
    this.children,
  });

  final String id;
  final Object? value;
  final TreeNodeChildren? children;
}

class TreeNodeChildren {
  TreeNodeChildren({this.order, this.values});

  final List<String>? order;
  final Map<String, TreeNodeSpec>? values;
}

/// A fold function: combine a node's value with its children's derived values.
typedef FoldFn<V, D> = D Function(V value, List<D> childDerived);

class _SemNode {
  _SemNode(this.id);
  final String id;

  late Source<Object?> valueCell;
  late Source<List<String>> childKeysCell;
  final Map<String, _SemNode> children = {};
  Computed<Object?>? slot;
}

/// A node whose children are being built.
class _OpenNode {
  _OpenNode(this.node, this.keys, this.specs);
  final _SemNode node;
  final List<String> keys;
  final Map<String, TreeNodeSpec>? specs;
  final List<String> childOrder = [];
  int next = 0;
}

/// A memoized semantic tree.
///
/// Build via [SemTree.build]. The child-slot map is fixed at build time;
/// inserting a brand-new child requires a fresh [build] (mirrors lazily-rs/
/// lazily-kt). Removals mutate the parent's child-keys cell.
class SemTree<V, D> {
  SemTree._(this._ctx, this._fold);

  final Context _ctx;
  final FoldFn<V, D> _fold;
  final Map<String, _SemNode> _nodes = {};
  late final String _rootId;

  /// Whether nodes read their children without computing them first.
  bool _direct = false;

  /// Build a [SemTree] from [rootSpec] using [fold].
  static SemTree<V, D> build<V, D>(
    Context ctx,
    TreeNodeSpec rootSpec,
    FoldFn<V, D> fold,
  ) {
    final tree = SemTree<V, D>._(ctx, fold);
    tree._rootId = rootSpec.id;
    tree._build(rootSpec);
    return tree;
  }

  /// Create the nodes, each before its children and each slot after them. An
  /// explicit stack, because the tree can nest as deep as its document.
  void _build(TreeNodeSpec rootSpec) {
    final open = <_OpenNode>[_openNode(rootSpec)];
    while (open.isNotEmpty) {
      final top = open.last;
      if (top.next < top.keys.length) {
        final spec = top.specs?[top.keys[top.next++]];
        if (spec != null) open.add(_openNode(spec));
        continue;
      }
      open.removeLast();
      final node = top.node;
      _finishNode(node, top.childOrder);
      if (open.isNotEmpty) {
        open.last.childOrder.add(node.id);
        open.last.node.children[node.id] = node;
      }
    }
  }

  _OpenNode _openNode(TreeNodeSpec spec) {
    final node = _SemNode(spec.id);
    node.valueCell = Source<Object?>(_ctx, spec.value);
    _nodes[spec.id] = node;
    final kids = spec.children;
    final specs = kids?.values;
    return _OpenNode(node, kids?.order ?? specs?.keys.toList() ?? [], specs);
  }

  void _finishNode(_SemNode node, List<String> childOrder) {
    node.childKeysCell = Source<List<String>>(_ctx, childOrder);

    // Register the computed AFTER childKeysCell is set, so it observes it.
    node.slot = Computed<Object?>(_ctx, (cx) {
      final v = cx.get(node.valueCell) as V;
      final keys = cx.get(node.childKeysCell);
      if (_direct || _computeBelow(node, keys)) {
        return _fold(v, _readChildren(cx, node, keys)) as Object?;
      }
      // A fold below threw. Read down to it, so that every node on the way
      // depends on it and the error surfaces from here.
      _direct = true;
      try {
        return _fold(v, _readChildren(cx, node, keys)) as Object?;
      } finally {
        _direct = false;
      }
    });
  }

  List<D> _readChildren(Compute cx, _SemNode node, List<String> keys) {
    final ds = <D>[];
    for (final kid in keys) {
      final child = node.children[kid];
      if (child != null) ds.add(cx.get(child.slot!) as D);
    }
    return ds;
  }

  /// Add the children of [node] that a read would compute to [out].
  void _addUncached(_SemNode node, List<String> keys, List<_SemNode> out) {
    for (final kid in keys) {
      final child = node.children[kid];
      if (child == null) continue;
      final slot = child.slot!;
      if (!slot.isEager && !_ctx.contains(slot)) out.add(child);
    }
  }

  /// Compute the uncached nodes below [node], children first and left to right,
  /// so that no read nests deeper than one level. Returns false if one threw.
  bool _computeBelow(_SemNode node, List<String> keys) {
    if (keys.isEmpty) return true;
    final stack = <_SemNode>[];
    _addUncached(node, keys, stack);
    if (stack.isEmpty) return true;
    try {
      // Parents first and right to left: the reverse of the order to compute
      // in.
      final order = <_SemNode>[];
      while (stack.isNotEmpty) {
        final below = stack.removeLast();
        order.add(below);
        _addUncached(below, below.childKeysCell.value, stack);
      }
      for (final below in order.reversed) {
        below.slot!();
      }
    } catch (_) {
      return false;
    }
    return true;
  }

  /// Set the value of node [id]. Throws [StateError] if absent.
  void setValue(String id, V value) {
    final node = _nodes[id];
    if (node == null) {
      throw StateError('SemTree: unknown node $id');
    }
    node.valueCell.value = value;
  }

  /// Remove child [childId] from parent [parentId]. Throws [StateError] if
  /// the parent is absent.
  void removeChild(String parentId, String childId) {
    final node = _nodes[parentId];
    if (node == null) {
      throw StateError('SemTree: unknown parent node $parentId');
    }
    final keys = node.childKeysCell.value.where((k) => k != childId).toList();
    node.childKeysCell.value = keys;
  }

  /// The root's derived value (reactive read).
  D value() => (_nodes[_rootId]!.slot!()) as D;

  /// The derived value of node [id], or null if absent.
  D? nodeValue(String id) {
    final node = _nodes[id];
    if (node?.slot == null) return null;
    return node!.slot!() as D;
  }

  /// Whether node [id]'s derived value is currently cached.
  bool isCached(String id) {
    final node = _nodes[id];
    if (node?.slot == null) return false;
    return _ctx.contains(node!.slot!);
  }

  /// The root slot handle.
  Computed<Object?> rootHandle() => _nodes[_rootId]!.slot!;

  /// The slot handle for node [id], or null if absent.
  Computed<Object?>? nodeHandle(String id) => _nodes[id]?.slot;
}
