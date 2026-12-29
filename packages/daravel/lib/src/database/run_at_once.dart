import 'dart:async';

/// Refuses what a closure that builds a query or a table gave, when it is a
/// [Future]: the closure is run at once and nothing waits for it, so what
/// it adds after its first `await` would be missing, a `WHERE` among it.
///
/// Dart takes an `async` closure for a `void Function(...)`, so this is
/// known only once it ran: `refuseFuture(callback(query) as Object?)`. As
/// Flutter's `setState` does with its callback.
@pragma('vm:prefer-inline')
void refuseFuture(Object? given) {
  if (given is Future<Object?>) {
    _refuse(given);
  }
}

/// [refuseFuture] ahead of the run, for a [closure] that is kept and runs
/// after another statement: one that says in its type that it gives a
/// Future, as an `async` closure does. A function declared `void f() async`
/// does not, and is refused when it runs. One that only throws gives `Never`,
/// which is a Future to the type system, and is left to throw.
void refuseAsync(Function? closure) {
  if (closure is Future<Object?> Function(Never) &&
      closure is! Never Function(Never)) {
    _refuse(null);
  }
}

Never _refuse(Future<Object?>? given) {
  // Refused here: an error of its own later is nobody's.
  given?.ignore();
  throw ArgumentError(
    'A closure that builds a query or a table cannot be async or give a '
    'Future: nothing waits for it, so what it adds after its first await '
    'would be missing. Get the value before the query (final ids = await '
    '...;), then use it in a closure without async.',
  );
}
