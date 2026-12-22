part of 'application.dart';

/// A setting whose state is kept in each isolate (`SESSION_DRIVER=array`)
/// or in each process (`SESSION_STORE=process`), as [scope] says
/// ([StateScope.isolate] or [StateScope.process]), and what a server of
/// several HTTP isolates or processes is told of it: [setting] as
/// `NAME=value`, [advice] one sentence or two on what goes wrong and what
/// to use instead.
typedef IsolateScopedSetting = ({
  String setting,
  String advice,
  StateScope scope,
});

/// What [ApplicationBuilder.withIsolateState] registers: the settings of a
/// package whose state is kept in each isolate or each process, for
/// [query].
typedef IsolateStateCheck = Iterable<IsolateScopedSetting> Function(
  IsolateStateQuery query,
);

/// What an [IsolateStateCheck] is asked with: before boot, from the
/// environment alone ([app] null), by a server whose `APP_ISOLATES` is
/// `auto` or unset, so that the number of isolates, the pool and hashing
/// are sized for one; once booted ([app] set), for what only the booted
/// application shows (a store of [ApplicationBuilder.withCacheStore], a
/// configuration of [ApplicationBuilder.withConfig], a route), which holds
/// the server to one isolate without booting it again
/// ([Application.holdForIsolateState]), warns a server of a number of
/// isolates or of several processes when it starts, and is noted by
/// `dartisan doctor` ([Application.isolateLocalState],
/// [Application.processLocalState]).
///
/// When and how often it is asked depends on the settings and the
/// command: a check is a pure query, giving the same answer for the same
/// query, that may be asked several times or not at all. It must not
/// start or set up anything.
///
/// A check that throws holds the server as if it named a setting of one
/// isolate: the setting names the check (the settings given to
/// [ApplicationBuilder.withIsolateState]) and the error, so the server
/// says why it serves one isolate rather than share what it should not.
final class IsolateStateQuery {
  IsolateStateQuery._(this.env, this.app, this._storeScope);

  /// The environment the server is sized with.
  final Env env;

  /// The booted application; null before boot, when only [env] is known.
  final Application? app;

  final StateScope? Function(String? store, bool locks) _storeScope;

  /// Where the cache store [store] (the default store, `CACHE_STORE`, when
  /// null) keeps its values, or with [locks] the narrower of its values
  /// and its locks: [StateScope.isolate], [StateScope.process] or
  /// [StateScope.cluster]. Before boot: the built-in `memory` and `array`
  /// stores are the isolate's and `process` the process's, unless
  /// [ApplicationBuilder.withCacheStore] registers a store of that name;
  /// any other store is null (not known). Once booted: as the
  /// [StateScope] of the store built for it says (and of its lock store,
  /// for [locks]). Null for a store that cannot be built.
  StateScope? cacheStoreScope(String? store, {bool locks = false}) =>
      _storeScope(store, locks);
}

/// A check of [ApplicationBuilder.withIsolateState] and the settings it
/// answers for.
typedef _RegisteredIsolateCheck = ({
  IsolateStateCheck check,
  Set<String> settings,
});

/// What the core itself tells of the well-known settings of the session
/// and MCP packages, read from the environment, for a package that
/// registers no check of its own for them (a version older than this
/// core): only values the environment sets.
const List<_RegisteredIsolateCheck> _coreIsolateChecks = [
  (check: _sessionsFromEnv, settings: {'SESSION_DRIVER', 'SESSION_STORE'}),
  (check: _mcpSessionsFromEnv, settings: {'MCP_SESSION_STORE'}),
  (check: _idempotentRoutes, settings: {}),
];

/// The cache stores [routes] name in `idempotent(store:)`. The default
/// store is `CACHE_STORE`, which is told of by itself.
Set<String> _idempotencyStores(Iterable<RouteEntry> routes) => {
  for (final route in routes) ?route.idempotency?.store,
};

/// `idempotent(store:)` on a store of one isolate or one process. The
/// `file` store counts as neither: the processes of a machine share it.
Iterable<IsolateScopedSetting> _idempotentRoutes(
  IsolateStateQuery query,
) sync* {
  for (final store in _idempotencyStores(query.app?.router.routes ?? [])) {
    final scope = query.cacheStoreScope(store, locks: true);
    final instead = switch (scope) {
      StateScope.isolate => 'process on one machine, or database or redis',
      StateScope.process when store != 'file' => 'database or redis',
      _ => null,
    };
    if (scope != null && instead != null) {
      yield (
        setting: 'idempotent(store: $store)',
        advice:
            'idempotent(store: $store) keeps answers in each ${scope.name}: '
            'a repeated request that reaches another one runs again. Use '
            '$instead.',
        scope: scope,
      );
    }
  }
}

const String _lostLogins =
    'a login handled by one is unknown to the others, which log the user '
    'out and refuse its CSRF token.';

/// `SESSION_DRIVER=array`, and `SESSION_DRIVER=cache` on a store of one
/// isolate or one process (`SESSION_STORE`, or the default cache store).
Iterable<IsolateScopedSetting> _sessionsFromEnv(IsolateStateQuery query) sync* {
  final env = query.env;
  final driver = env.maybeString('SESSION_DRIVER')?.trim();
  if (driver == 'array') {
    yield (
      setting: 'SESSION_DRIVER=array',
      advice:
          'SESSION_DRIVER=array keeps sessions in each isolate: '
          '$_lostLogins Use the database, file or redis driver.',
      scope: StateScope.isolate,
    );
  } else if (driver == 'cache') {
    final named = env.maybeString('SESSION_STORE')?.trim() ?? '';
    final store = named.isEmpty ? null : named;
    final setting = store == null
        ? 'SESSION_DRIVER=cache'
        : 'SESSION_STORE=$store';
    switch (query.cacheStoreScope(store)) {
      case StateScope.isolate:
        yield (
          setting: setting,
          advice:
              '$setting keeps sessions in a cache store of each isolate: '
              '$_lostLogins Use SESSION_STORE=process (or database or '
              'redis), or another driver.',
          scope: StateScope.isolate,
        );
      case StateScope.process:
        yield (
          setting: setting,
          advice:
              '$setting keeps sessions in a cache store of each process: '
              '$_lostLogins Use SESSION_STORE=database or redis, or '
              'another driver.',
          scope: StateScope.process,
        );
      case StateScope.cluster || null:
        break;
    }
  }
}

/// `MCP_SESSION_STORE` on a store of one isolate or one process.
Iterable<IsolateScopedSetting> _mcpSessionsFromEnv(
  IsolateStateQuery query,
) sync* {
  final store = query.env.maybeString('MCP_SESSION_STORE')?.trim() ?? '';
  if (store.isEmpty) {
    return;
  }
  const lost =
      'a client that started its session on one gets 404 Not Found from '
      'another.';
  switch (query.cacheStoreScope(store)) {
    case StateScope.isolate:
      yield (
        setting: 'MCP_SESSION_STORE=$store',
        advice:
            'MCP_SESSION_STORE=$store keeps MCP sessions in each isolate: '
            '$lost Use MCP_SESSION_STORE=process (or database or redis).',
        scope: StateScope.isolate,
      );
    case StateScope.process:
      yield (
        setting: 'MCP_SESSION_STORE=$store',
        advice:
            'MCP_SESSION_STORE=$store keeps MCP sessions in each process: '
            '$lost Use MCP_SESSION_STORE=database or redis.',
        scope: StateScope.process,
      );
    case StateScope.cluster || null:
      break;
  }
}
