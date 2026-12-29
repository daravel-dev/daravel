import 'package:meta/meta.dart';

import '../foundation/container.dart';

/// Data of one request, job or command (Laravel 11's `Context`).
final class ContextRepository {
  /// The context added to every log entry.
  final Map<String, Object?> data = <String, Object?>{};

  /// Context kept out of the logs, still carried to queued jobs.
  final Map<String, Object?> hidden = <String, Object?>{};

  /// JSON-safe snapshot carried in queued job payloads (`null` when empty).
  Map<String, Object?>? dehydrate() => data.isEmpty && hidden.isEmpty
      ? null
      : {
          'data': {...data},
          'hidden': {...hidden},
        };

  /// Restores the context from a job's [snapshot].
  void hydrate(Map<String, Object?>? snapshot) {
    if (snapshot == null) {
      return;
    }
    data.addAll(_map(snapshot['data']));
    hidden.addAll(_map(snapshot['hidden']));
  }

  static Map<String, Object?> _map(Object? value) => switch (value) {
    final Map<Object?, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) '$key': value,
    },
    _ => const {},
  };
}

/// Laravel 11's `Context`: data that belongs to the current request, job or
/// command, added to every log record and carried into the jobs it
/// dispatches:
///
/// ```dart
/// Context.add('tenant_id', tenant.id);   // in a middleware
/// Context.addHidden('api_token', token); // carried, never logged
/// Context.get<int>('tenant_id');         // later, or inside the queued job
/// ```
///
/// Values must be JSON-encodable, like job data. Outside any scope the data
/// belongs to the isolate and stays until it is removed: use fixed keys
/// there. A queue worker takes away after each job, and the scheduler each
/// minute, what was added around them since it began (by a listener of
/// `JobProcessing`, say).
abstract final class Context {
  static final ContextRepository _isolate = ContextRepository();

  /// The repository of the current scope (created on first use).
  static ContextRepository get current {
    Scope.ensureNotLeftBySingleton('Context');
    return _current;
  }

  /// [current], to read: a singleton's factory may find nothing at any time.
  static ContextRepository get _current {
    final Scope? scope;
    try {
      scope = Container.current.currentScope;
    } on StateError {
      return _isolate;
    }
    if (scope == null) {
      return _isolate;
    }
    final existing = scope.get<ContextRepository>();
    if (existing != null) {
      return existing;
    }
    final created = ContextRepository();
    scope.put<ContextRepository>(created);
    return created;
  }

  /// Adds [key] to the log context of this request or job.
  static void add(String key, Object? value) => current.data[key] = value;

  /// Adds every entry of [values] to the log context.
  static void addMany(Map<String, Object?> values) =>
      current.data.addAll(values);

  /// Adds [key] only when it is not set yet.
  static void addIf(String key, Object? value) =>
      current.data.putIfAbsent(key, () => value);

  /// Appends [values] to the list at [key] (`Context::push`).
  static void push(String key, List<Object?> values) {
    final existing = current.data[key];
    current.data[key] = [if (existing is List<Object?>) ...existing, ...values];
  }

  /// The context value [key], or [fallback].
  static T? get<T>(String key, [T? fallback]) =>
      _current.data[key] as T? ?? fallback;

  /// Whether the context holds [key].
  static bool has(String key) => _current.data.containsKey(key);

  /// Removes [key] from the context.
  static void forget(String key) => current.data.remove(key);

  /// Every visible entry.
  static Map<String, Object?> all() => Map.unmodifiable(_current.data);

  /// Carried into queued jobs like the rest, but never logged.
  static void addHidden(String key, Object? value) =>
      current.hidden[key] = value;

  /// The hidden context value [key], or [fallback].
  static T? getHidden<T>(String key, [T? fallback]) =>
      _current.hidden[key] as T? ?? fallback;

  /// Whether the hidden context holds [key].
  static bool hasHidden(String key) => _current.hidden.containsKey(key);

  /// Removes [key] from the hidden context.
  static void forgetHidden(String key) => current.hidden.remove(key);

  /// The whole hidden context.
  static Map<String, Object?> allHidden() => Map.unmodifiable(_current.hidden);

  /// Notes what the current context holds. The function it answers puts it
  /// back to that: for a loop that lasts, so that what each round adds goes
  /// with the round (Laravel's worker resets its scope before each job).
  @internal
  static void Function() keep() {
    final repository = _current;
    final data = {...repository.data};
    final hidden = {...repository.hidden};
    return () {
      repository.data
        ..clear()
        ..addAll(data);
      repository.hidden
        ..clear()
        ..addAll(hidden);
    };
  }

  /// What a queued job carries (`null` when empty).
  @internal
  static Map<String, Object?>? get carried {
    try {
      final scope = Container.current.currentScope;
      return (scope == null ? _isolate : scope.record<ContextRepository>())
          ?.dehydrate();
    } on StateError {
      return _isolate.dehydrate();
    }
  }

  /// Visible entries without creating a repository (for log records).
  static Map<String, Object?> get forLogging {
    try {
      final scope = Container.current.currentScope;
      return scope == null
          ? _isolate.data
          : scope.record<ContextRepository>()?.data ?? const {};
    } on StateError {
      return _isolate.data;
    }
  }
}
