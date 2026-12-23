import 'dart:async';

import 'package:daravel/daravel.dart';

/// Opens a scope on a container, runs a body in it, and ends once the scope
/// has.
abstract class ScopeOpener {
  const ScopeOpener();

  Future<R> call<R>(
    Container container,
    String name,
    FutureOr<R> Function(Scope scope) body,
  );
}

/// Every way the framework opens the scope of a piece of work: the one of a
/// job, a command and a request of `dart:io`, and the one of a request on a
/// server transport, whose end nobody waits for.
const Map<String, ScopeOpener> scopeOpeners = {
  'runScoped': _RunScoped(),
  'startScopedWith': _StartScopedWith(),
};

final class _RunScoped extends ScopeOpener {
  const _RunScoped();

  @override
  Future<R> call<R>(
    Container container,
    String name,
    FutureOr<R> Function(Scope scope) body,
  ) => container.runScoped(name, body);
}

final class _StartScopedWith extends ScopeOpener {
  const _StartScopedWith();

  @override
  Future<R> call<R>(
    Container container,
    String name,
    FutureOr<R> Function(Scope scope) body,
  ) async {
    final result = Completer<R>();
    late final Scope opened;
    container.startScopedWith(
      const {},
      name,
      (scope) {
        opened = scope;
        // No future of its own for a body that is done at once.
        final made = body(scope);
        if (made is Future<R>) {
          return made.then(result.complete);
        }
        result.complete(made);
      },
      onUncaughtError: Zone.current.handleUncaughtError,
      onFailure: result.completeError,
    );
    final value = await result.future;
    while (!opened.disposed) {
      await Future<void>.delayed(Duration.zero);
    }
    return value;
  }
}
