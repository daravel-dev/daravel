part of 'application.dart';

/// A setting whose state is kept in each isolate (`SESSION_DRIVER=array`)
/// and what a server of several HTTP isolates is told of it: [setting] as
/// `NAME=value`, [advice] one sentence or two on what goes wrong and what
/// to use instead.
typedef IsolateScopedSetting = ({String setting, String advice});

/// What [ApplicationBuilder.withIsolateState] registers: the settings of a
/// package whose state is kept in each isolate, for [query].
typedef IsolateStateCheck = Iterable<IsolateScopedSetting> Function(
  IsolateStateQuery query,
);

/// What an [IsolateStateCheck] is asked with. It is asked twice for a
/// server whose `APP_ISOLATES` is `auto` or unset: before boot, from the
/// environment alone ([app] is null), so that the number of isolates, the
/// pool and hashing are sized for one; and once booted ([app] set), for
/// what only the booted application shows (a store of
/// [ApplicationBuilder.withCacheStore], a configuration of
/// [ApplicationBuilder.withConfig]), which holds the server to one isolate
/// without booting it again ([Application.holdForIsolateState]). With a
/// number of isolates it is asked once booted, and what it names is
/// logged as a warning when the server starts and noted by `dartisan
/// doctor` ([Application.isolateLocalState]).
///
/// A check that throws names nothing.
final class IsolateStateQuery {
  IsolateStateQuery._(this.env, this.app, this._isolateLocalStore);

  /// The environment the server is sized with.
  final Env env;

  /// The booted application; null before boot, when only [env] is known.
  final Application? app;

  final bool Function(String? store, bool locks) _isolateLocalStore;

  /// Whether the cache store [store] (the default store, `CACHE_STORE`,
  /// when null) keeps its values in each isolate, or with [locks] its
  /// values or its locks. Before boot: the built-in `memory` and `array`
  /// stores, unless [ApplicationBuilder.withCacheStore] registers a store
  /// of that name. Once booted: as the [StateScope] of the store built for
  /// it says (and of its lock store, for [locks]). A store that cannot be
  /// built is not.
  bool cacheStoreIsIsolateLocal(String? store, {bool locks = false}) =>
      _isolateLocalStore(store, locks);
}
