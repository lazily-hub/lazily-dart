// A scope that ends disposes every member, also when a cleanup throws. The
// caller gets the first error.
import 'package:lazily/lazily.dart';
import 'package:test/test.dart';

/// What [run] throws, or null.
Object? thrown(void Function() run) {
  try {
    run();
  } catch (error) {
    return error;
  }
  return null;
}

class Members {
  /// Adds a source, a computed and one effect for each entry of [errors] to
  /// [scope]. The cleanup of an effect throws its entry, unless it is null.
  Members(this.ctx, TeardownScope scope, List<Object?> errors)
      : src = Source<int>(ctx, 0),
        runs = List.filled(errors.length, 0) {
    nodes.add(scope.source<int>(0));
    final computed = scope.computed<int>((cx) => cx.get(src));
    computed.value;
    nodes.add(computed);
    for (var i = 0; i < errors.length; i++) {
      nodes.add(scope.effect((cx) {
        cx.get(src);
        runs[i]++;
        return () {
          cleaned.add(i);
          final error = errors[i];
          if (error != null) throw error;
        };
      }));
    }
  }

  final Context ctx;
  final Source<int> src;
  final List<GraphNode> nodes = [];
  final List<int> runs;
  final List<int> cleaned = [];

  void expectGone() {
    expect(cleaned, [for (var i = runs.length - 1; i >= 0; i--) i],
        reason: 'every cleanup ran once, the last effect first');
    expect(nodes.map(ctx.isNodeDisposed), everyElement(isTrue));
    expect(ctx.dependentCount(src), 0);
    src.value = 1;
    expect(runs, everyElement(1), reason: 'no effect runs again');
  }
}

void main() {
  test('end() disposes every member when a cleanup throws', () {
    final ctx = Context();
    final scope = ctx.scope();
    final members = Members(ctx, scope, [null, 'cleanup', null]);
    expect(thrown(scope.end), 'cleanup');
    expect(scope.isEnded, isTrue);
    expect(scope.length, 0);
    expect(thrown(scope.end), isNull, reason: 'a second end() does nothing');
    members.expectGone();
  });

  test('the first of several errors reaches the caller, with its stack', () {
    final ctx = Context();
    final scope = ctx.scope();
    // The last effect is disposed first.
    final members = Members(ctx, scope, ['third', 'second']);
    Never cleanupThatThrows() => throw 'first';
    scope.effect((_) => cleanupThatThrows);
    try {
      scope.end();
      fail('end() did not throw');
    } on String catch (error, stack) {
      expect(error, 'first');
      expect('$stack', contains('cleanupThatThrows'));
    }
    members.expectGone();
  });

  test('withScope disposes every member when a cleanup throws', () {
    final ctx = Context();
    late Members members;
    expect(
        thrown(() => ctx.withScope(
            (scope) => members = Members(ctx, scope, [null, 'cleanup', null]))),
        'cleanup');
    members.expectGone();
  });

  // The async plane ignores the error of a cleanup, so none reaches the caller.
  final teardowns =
      <String, Future<void> Function(AsyncContext, AsyncTeardownScope)>{
    'scope': (_, scope) => scope.end(),
    'context': (ctx, _) => ctx.disposeAsync(),
  };
  teardowns.forEach((name, teardown) {
    test('an async $name finishes when cleanups throw', () async {
      final ctx = AsyncContext();
      final src = ctx.cell(0);
      final scope = ctx.scope();
      var cleaned = 0;
      final effects = [
        for (var i = 0; i < 4; i++)
          scope.effectAsync((cc) async {
            cc.getCell(src);
            // A cleanup may be synchronous or asynchronous.
            if (i.isEven) {
              return () {
                cleaned++;
                throw 'cleanup';
              };
            }
            return () async {
              cleaned++;
              throw 'cleanup';
            };
          })
      ];
      await pumpEventQueue();
      await teardown(ctx, scope);
      expect(cleaned, 4);
      expect(effects.map(ctx.isEffectActive), everyElement(isFalse));
      expect(ctx.dependentCount(src), 0);
    });
  });
}
