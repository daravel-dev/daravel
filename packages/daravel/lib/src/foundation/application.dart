import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max;

import 'package:crypto/crypto.dart' show sha256;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'clock.dart';
import 'lock_extensions.dart';
import 'maintenance_mode.dart';

import '../auth/auth_manager.dart';
import '../auth/authorization.dart';
import '../auth/contracts.dart';
import '../auth/encryption.dart';
import '../auth/env_encryption.dart';
import '../auth/hashing.dart';
import '../auth/jwt.dart';
import '../cache/cache.dart';
import '../cache/maintenance_mode.dart';
import '../cache/stores.dart';
import '../database/database_config.dart';
import '../concurrency/concurrency.dart';
import '../concurrency/kept_timer.dart';
import '../database/database_manager.dart';
import '../database/orphaned_session_ender.dart';
import '../database/query_executor.dart';
import '../database/orm/discarded_attributes.dart';
import '../database/orm/model.dart';
import '../database/orm/model_definition.dart';
import '../database/orm/model_registry.dart';
import '../database/schema/migration.dart';
import '../database/seeding/seeder.dart';
import '../observability/health.dart';
import '../observability/live_doctor.dart';
import '../observability/metrics.dart';
import '../support/cache_facade.dart';
import '../support/brand.dart';
import '../support/request_id.dart';
import '../translation/translator.dart';
import '../storage/storage.dart';
import '../events/events.dart';
import '../http/client.dart';
import '../http/client_breaker.dart';
import '../http/exception_handler.dart';
import '../http/error_report.dart';
import '../http/handler_concurrency.dart';
import '../http/headers.dart';
import '../http/middleware/body_limits.dart';
import '../http/proxy/shadow_parity.dart';
import '../http/proxy/upstream_proxy.dart';
import '../http/middleware/maintenance_mode.dart';
import '../http/middleware/method_override.dart';
import '../http/middleware/validate_signature.dart';
import '../http/cancel_on_timeout.dart';
import '../http/http_exceptions.dart';
import '../http/kernel.dart';
import '../http/realtime.dart';
import '../features/feature.dart';
import '../http/middleware.dart';
import '../http/middleware/trust_proxies.dart';
import '../http/multipart.dart';
import '../http/middleware/cache_headers.dart';
import '../http/middleware/compression_metrics.dart';
import '../http/rate_limiter.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../http/server_engine.dart';
import '../http/server_transport.dart';
import '../http/static_files.dart';
import '../notifications/notification_manager.dart';
import '../mail/mail_config.dart';
import '../mail/mailer.dart';
import '../mail/smtp.dart';
import '../mail/theme.dart';
import '../mail/transport.dart';
import '../logging/logger.dart';
import '../logging/throttled_reporter.dart';
import '../queue/drivers.dart';
import '../queue/job.dart';
import '../queue/queue_manager.dart';
import '../routing/openapi.dart';
import '../routing/route_entry.dart';
import '../routing/router.dart';
import '../routing/url_signer.dart';
import '../schedule/schedule.dart';
import '../broadcasting/app_provider.dart';
import '../broadcasting/broadcast_config.dart';
import '../broadcasting/broadcast_manager.dart';
import '../broadcasting/channel_registry.dart';
import '../broadcasting/cluster.dart';
import '../broadcasting/pusher_observer.dart';
import '../broadcasting/pusher_server.dart';
import '../server/broadcast.dart';
import '../server/coordinator.dart';
import '../server/exit_backstop.dart';
import '../server/memory_watch.dart';
import '../server/process_supervisor.dart';
import '../server/session_endings.dart';
import '../server/supervisor.dart';
import '../server/swap_report.dart';
import '../validation/auth_rules.dart';
import 'config.dart';
import 'config_validator.dart';
import 'container.dart';
import 'detached.dart';
import 'diagnosis_line.dart';
import 'drain.dart';
import 'locale.dart';
import 'env.dart';
import 'ids.dart';
import 'exceptions.dart';
import 'native_memory.dart';
import 'plain_spelling.dart';
import 'processors.dart';
import 'safe_directories.dart';
import 'serve_guard.dart';
import 'server_sizing.dart';
import 'service_provider.dart';
import 'shared_result.dart';
import 'start_stop.dart';
import 'string_encrypter.dart';
import 'url_redaction.dart';

part 'cache_jwt_denylist.dart';
part 'cache_rate_limit_store.dart';
part 'embedded_workers.dart';
part 'isolate_state.dart';

/// Ends the boot of an application that was shut down meanwhile.
final class _StoppedBeforeBooted extends StateError {
  _StoppedBeforeBooted()
    : super('The application was shut down before it had booted.');
}

/// The boot of one provider of [app], in the zone of what it starts.
final class _ProviderBoot {
  _ProviderBoot(this.app);

  final Application app;
  bool over = false;
}

final class _RoutingConfig {
  const _RoutingConfig({
    this.api,
    this.web,
    this.apiMiddleware,
    this.webMiddleware,
    this.apiPrefix = '/api',
    this.health = '/up',
    this.then = const <void Function(Router)>[],
  });

  final void Function(Router router)? api;
  final void Function(Router router)? web;
  final List<Object>? apiMiddleware;
  final List<Object>? webMiddleware;
  final String apiPrefix;
  final String? health;
  final List<void Function(Router router)> then;
}

/// The application: owns the container, configuration, router and kernel
/// (BLUEPRINT_V2 §7.1.2, §5.3).
final class Application {
  Application._(this._builder)
    : basePath = _builder.basePath,
      container = Container(),
      router = Router(),
      middleware = MiddlewareRegistry(),
      // Named here: `http` does not know `cache`.
      exceptions = ExceptionHandler()..unavailable<CacheUnreachableException>();

  /// Starts fluent configuration (`Application.configure(basePath: ...)`).
  static ApplicationBuilder configure({String? basePath}) =>
      ApplicationBuilder(basePath: basePath ?? Directory.current.path);

  final ApplicationBuilder _builder;

  /// Project root used to locate `.env`, `database/`, `storage/`.
  final String basePath;

  /// The service container.
  final Container container;

  /// The routes.
  final Router router;

  /// The middleware registry.
  final MiddlewareRegistry middleware;

  /// Turns exceptions into responses.
  final ExceptionHandler exceptions;

  /// The environment, loaded at boot.
  late final Env env;

  /// The configuration, loaded at boot.
  late final ConfigRepository config;

  /// The application logger.
  late final Logger logger;

  /// The HTTP kernel.
  late final HttpKernel kernel;

  /// Whether [boot] got as far as creating [logger]: a shutdown after a
  /// boot that failed or never ran must not read it.
  bool _hasLogger = false;

  SharedResult<void>? _booting;
  bool _booted = false;
  bool _draining = false;
  ServerEngine? _engine;

  /// The shutdown timeout [serve] ran with: the release comes once [_engine]
  /// is null again.
  Duration? _servedTimeout;

  /// Channel to the process coordinator (`process`-scope rate limits, locks,
  /// cache). Set by the [Supervisor] before boot; in-process otherwise.
  CoordinatorChannel? coordinator;

  bool _supervised = false;

  /// Whether this is a worker isolate of a [Supervisor] (`APP_ISOLATES` >
  /// 1), set before [boot] and fixed after it: what the supervisor does
  /// for all of its workers (a rolling restart, through
  /// [ApplicationBuilder.withSupervisorHook]) a worker need not do on its
  /// own. False with one isolate, in the main isolate, and in embedded
  /// workers (`SERVER_EMBED_*`).
  bool get supervised => _supervised;

  /// Marks this application as a [Supervisor]'s worker; the supervisor
  /// calls it before [boot]. Throws a [StateError] once booting started.
  void markSupervised() {
    if (_booting != null) {
      throw StateError('markSupervised() must be called before boot().');
    }
    _supervised = true;
  }

  Timer? _metricsTimer;
  LiveDoctor? _liveDoctor;

  /// Whether [boot] has completed.
  bool get booted => _booted;

  /// Whether the server is shutting down (health endpoint answers 503).
  bool get draining => _draining;

  /// The liveness probe path (`withRouting(health: ...)`, `/up` by
  /// default); `null` when the probes are turned off.
  String? get healthPath => _builder._routing?.health;

  /// The running server engine, if any.
  ServerEngine? get engine => _engine;

  /// The HTTP engine registered as [name] with
  /// [ApplicationBuilder.withHttpEngine], made from [env], or `null`.
  @experimental
  ServerTransport? httpEngine(String name) =>
      _builder._httpEngines[name]?.call(env);

  /// The transport [ServeOptions.engine] names ([engine], or the
  /// `DARAVEL_ENGINE` of the process when null) and its name; `null` for
  /// `dart:io`. A name this application registers nothing under is a
  /// [ConfigException] that lists the ones it can serve with: a setting
  /// that was mistyped, or a package whose registration is missing, does
  /// not serve with another engine than the one asked for. The server asks
  /// before it starts, and `dartisan doctor`.
  @experimental
  (String, ServerTransport)? selectHttpEngine(String? engine) {
    final named = (engine ?? Platform.environment['DARAVEL_ENGINE'])?.trim();
    if (named == null || named.isEmpty || named == ServeOptions.ioEngine) {
      return null;
    }
    final transport =
        httpEngine(named) ?? ServerTransport.forTests(named)?.call(env);
    if (transport != null) {
      return (named, transport);
    }
    if (named == 'native') {
      throw const ConfigException(
        'DARAVEL_ENGINE=native, but this application does not register the '
        'native engine: run `dartisan install native` (package:daravel_native '
        'and .withNativeEngine() on the application builder), or use '
        'DARAVEL_ENGINE=io (dart:io, the default).',
      );
    }
    final others = _builder._httpEngines.keys.where((name) => name != 'native');
    throw ConfigException(
      'DARAVEL_ENGINE "$named" is not an HTTP engine: use '
      '${['io (dart:io, the default)', ...others].join(', ')} or native '
      '(package:daravel_native, registered with withNativeEngine()).',
    );
  }

  /// The prefixes the broadcasting HTTP API is served under (`''` for the
  /// application's own routes): load shedding never refuses a broadcast
  /// another server publishes through `<prefix>/apps/{id}/events`.
  @internal
  Iterable<String> get broadcastPublishPrefixes => _broadcastPublishPrefixes;
  final Set<String> _broadcastPublishPrefixes = {};

  /// Adds environment overrides to an application that has not started
  /// booting, for a host that receives a built [Application] rather than
  /// its builder (a worker isolate, a test harness, `serveWith`).
  ///
  /// The highest precedence, as [ApplicationBuilder.withEnv]: an override
  /// wins over the process environment and the `.env` file, and since it is
  /// applied last it also wins over a `withEnv` value of the same name.
  /// Only what the parent of a child of `APP_PROCESSES` hands it wins over
  /// an override.
  /// Throws a [StateError] once [boot] was called.
  void overrideEnv(Map<String, String> overrides) {
    if (_booting != null) {
      throw StateError(
        'overrideEnv() must be called before boot(): the environment is '
        'read once, when the application boots.',
      );
    }
    _envOverrides = <String, String>{..._envOverrides, ...overrides};
  }

  Map<String, String> _envOverrides = const <String, String>{};

  /// Sizes `APP_ISOLATES=auto` and `DB_POOL_SIZE=auto` as a server does
  /// when it boots ([planServerSizing] with `server: true`): the pool is
  /// sized for the isolates, also when `DB_POOL_SIZE` is unset and
  /// `APP_ISOLATES=auto` (unless the default connection is SQLite). Without it, as for a console command, the pool
  /// of `DB_POOL_SIZE=auto` is 10. [serveWith] calls it, and so can a
  /// command that reports on the server (`dartisan doctor`). Throws a
  /// [StateError] once [boot] was called.
  ///
  /// [vmArguments] are the VM flags of the server it sizes for, when that
  /// is another process than this one (`dartisan doctor` passes those of
  /// `DART_VM_OPTIONS`), as [isolateRunBudget] reads them.
  void sizeForServing({List<String>? vmArguments}) {
    if (_booting != null) {
      throw StateError(
        'sizeForServing() must be called before boot(): the environment is '
        'read once, when the application boots.',
      );
    }
    _sizesServer = true;
    _sizingVmArguments = vmArguments;
  }

  bool _sizesServer = false;
  List<String>? _sizingVmArguments;

  /// Holds the number `APP_ISOLATES=auto` (or an unset one) chose to 1,
  /// once booted, for what the environment did not show before boot, and
  /// returns the settings that hold it: those of [isolateScopedSettings]
  /// (a store of [ApplicationBuilder.withCacheStore] or of a provider
  /// whose scope is the isolate, a setting of a package's
  /// [ApplicationBuilder.withIsolateState]), and `DB_CONNECTION` when the
  /// default connection is SQLite only in the configuration
  /// ([ApplicationBuilder.withDatabaseConnection] or
  /// [ApplicationBuilder.withConfig]); empty when it chose one isolate,
  /// when `APP_ISOLATES` is a number, when there are none, and when called
  /// again. [serverSizing] is then the held plan
  /// ([ServerSizing.heldAfterBoot]): the server runs one isolate, while
  /// what was sized at boot (the pool, hashing, the `APP_ISOLATES` of
  /// [env]) stays sized for the number chosen, which its line says.
  /// [serveWith] and `dartisan doctor` call it, so the application boots
  /// once. Throws a [StateError] before [boot].
  List<String> holdForIsolateState() {
    if (_booting == null) {
      throw StateError(
        'holdForIsolateState() must be called after boot(): the stores '
        'are known once the application is booted.',
      );
    }
    final sizing = _serverSizing;
    if (sizing == null ||
        (sizing.isolates ?? 0) <= 1 ||
        sizing.sizedFor != null) {
      return const [];
    }
    final db = config.section<DatabaseConfig>();
    final sqlite =
        !sizing.sqlite &&
        db.connections[db.defaultConnection]?.driver == 'sqlite';
    final missed = [
      if (sqlite) 'DB_CONNECTION=${db.defaultConnection}',
      ...isolateScopedSettings(),
    ];
    if (missed.isNotEmpty) {
      _serverSizing = sizing.heldAfterBoot(missed, sqlite: sqlite);
    }
    return missed;
  }

  /// The settings whose store, queue or state is kept in each isolate, as
  /// the booted application shows them: those of [isolateLocalState]
  /// (`CACHE_STORE`, `CACHE_LIMITER`, `PENNANT_STORE=array` and the
  /// settings of [ApplicationBuilder.withIsolateState]), and
  /// `QUEUE_CONNECTION` and `QUEUE_UNIQUE_LOCK_STORE` (the values or the
  /// locks of the store it names: unique jobs, the scheduler's overlap
  /// locks and the queue's signals), as the [StateScope] of what they
  /// name says (`CACHE_STORE=memory`, or a store of
  /// [ApplicationBuilder.withCacheStore] whose scope is the isolate). Each
  /// is held to one isolate by `APP_ISOLATES=auto`: the environment shows
  /// the built-in stores before boot, and [holdForIsolateState] the
  /// others. A store or connection that cannot be built is not named.
  List<String> isolateScopedSettings() {
    final queue = config.section<QueueConfig>();
    bool isolate(StateScope? Function() scope) {
      try {
        return scope() == StateScope.isolate;
      } on Object {
        return false;
      }
    }

    return [
      for (final kept in isolateLocalState(2)) kept.setting,
      if (isolate(() {
        final driver = container.make<QueueManager>().connection(
          queue.defaultConnection,
        );
        return driver is SyncQueue ? null : driver.scope;
      }))
        'QUEUE_CONNECTION=${queue.defaultConnection}',
      if (_bootedStoreIsIsolateLocal(queue.uniqueLockStore, locks: true))
        'QUEUE_UNIQUE_LOCK_STORE=${queue.uniqueLockStore}',
    ];
  }

  /// Whether the cache store [name] (the default store when null) keeps
  /// its values in each isolate, or with [locks] its values or its locks
  /// (the lock store of [CacheManager.extend]), as the booted application
  /// builds it. One that cannot be built is not.
  bool _bootedStoreIsIsolateLocal(String? name, {bool locks = false}) =>
      _bootedStoreScope(name, locks: locks) == StateScope.isolate;

  /// Where the cache store [name] (the default store when null) keeps its
  /// values, or with [locks] the narrower of its values and its locks, as
  /// the booted application builds it; null when it cannot be built.
  StateScope? _bootedStoreScope(String? name, {bool locks = false}) {
    try {
      final repository = container.make<CacheManager>().store(name);
      final values = repository.store.scope;
      if (!locks) {
        return values;
      }
      final held = (repository.lockStore ?? repository.store).scope;
      return held.index < values.index ? held : values;
    } on Object {
      return null;
    }
  }

  /// Whether the processes of this machine, or with [instances] every
  /// instance, share the values of the cache store [name] (the default store
  /// when null), and with [locks] its locks too, as the booted application
  /// builds it; [unknown] when it cannot be built.
  bool _storeIsShared(
    String? name, {
    required bool instances,
    bool locks = false,
    bool unknown = true,
  }) {
    try {
      return container
          .make<CacheManager>()
          .store(name)
          .isShared(instances: instances, locks: locks);
    } on Object {
      return unknown;
    }
  }

  /// The settings of [ApplicationBuilder.withIsolateState], asked with
  /// [env] before boot ([booted] false) or of the booted application, of
  /// either scope, and those the core tells of the session and MCP
  /// settings no check answers for. A check that throws names itself,
  /// kept in each isolate: the server is held rather than split what the
  /// check would have named.
  List<IsolateScopedSetting> _packageIsolateState(
    Env env, {
    required bool booted,
  }) {
    final query = IsolateStateQuery._(
      env,
      booted ? this : null,
      booted
          ? (store, locks) =>
                // Kept by no process for itself, and not by the cluster.
                switch (_bootedStoreScope(store, locks: locks)) {
                  StateScope.process
                      when _storeIsShared(
                        store,
                        instances: false,
                        locks: locks,
                      ) =>
                    null,
                  final scope => scope,
                }
          : (store, _) {
              try {
                return _builtInStoreScope(
                  store ?? CacheConfig.fromEnv(env).defaultStore,
                );
              } on Object {
                return null;
              }
            },
    );
    final registered = _builder._isolateStateChecks;
    final answered = {for (final check in registered) ...check.settings};
    final checks = [
      ...registered,
      for (final core in _coreIsolateChecks)
        if (!core.settings.any(answered.contains)) core,
    ];
    return [
      for (final (index, registered) in checks.indexed)
        ...() {
          try {
            return registered.check(query).toList();
          } on Object catch (error) {
            final name = registered.settings.isEmpty
                ? '#${index + 1}'
                : 'for ${registered.settings.join(', ')}';
            return <IsolateScopedSetting>[
              (
                setting: 'withIsolateState check $name (threw $error)',
                advice:
                    'The withIsolateState check $name threw $error, so '
                    'what it would name is taken as kept in each isolate: '
                    'fix the check, or the package that registers it.',
                scope: StateScope.isolate,
              ),
            ];
          }
        }(),
    ];
  }

  /// Whether [name] is the built-in `memory` store (`array` too, unless a
  /// store has that name), which keeps its state in each isolate, rather
  /// than a store of [ApplicationBuilder.withCacheStore] of that name.
  bool _builtInIsolateStore(String name) =>
      _builtInStoreScope(name) == StateScope.isolate;

  /// Where the built-in store [name] keeps its values, before boot: the
  /// isolate for `memory` (and `array`, unless a store has that name), the
  /// process for `process`; null for a store of
  /// [ApplicationBuilder.withCacheStore] of that name, and any other.
  StateScope? _builtInStoreScope(String name) {
    final stores = _builder._cacheStores.keys;
    final resolved =
        name == CacheManager.arrayStore &&
            !stores.contains(CacheManager.arrayStore)
        ? 'memory'
        : name;
    if (stores.contains(resolved)) {
      return null;
    }
    return switch (resolved) {
      'memory' => StateScope.isolate,
      'process' => StateScope.process,
      _ => null,
    };
  }

  /// The store of features `PENNANT_STORE` names in [env]: `array` (kept
  /// in each isolate, the default with `APP_ENV=testing`) or `database`.
  static String _pennantStore(Env env) => env.string(
    'PENNANT_STORE',
    env.string('APP_ENV', 'production') == 'testing' ? 'array' : 'database',
  );

  /// The settings of [read] whose built-in store, queue or state is kept
  /// in each isolate (`memory`, `array`, `PENNANT_STORE=array`), and those
  /// the checks of [ApplicationBuilder.withIsolateState] name from the
  /// environment, before boot: a name that
  /// [ApplicationBuilder.withCacheStore] or
  /// [ApplicationBuilder.withQueueDriver] registers is not the built-in
  /// one, and [isolateScopedSettings] sees it once booted. A value that
  /// cannot be read names nothing; the configuration refuses it after
  /// this.
  List<String> _isolateScopedInEnv(Env read) {
    final CacheConfig cache;
    final QueueConfig queue;
    final String pennant;
    try {
      cache = CacheConfig.fromEnv(read);
      queue = QueueConfig.fromEnv(read);
      pennant = _pennantStore(read);
    } on Object {
      return const [];
    }
    final limiter = cache.limiter;
    return [
      if (_builtInIsolateStore(cache.defaultStore))
        'CACHE_STORE=${cache.defaultStore}',
      // `process` is the coordinator's, whatever store has that name.
      if (limiter != null && _builtInIsolateStore(limiter))
        'CACHE_LIMITER=$limiter',
      if (queue.defaultConnection == 'memory' &&
          !_builder._queueDrivers.containsKey('memory'))
        'QUEUE_CONNECTION=memory',
      if (_builtInIsolateStore(queue.uniqueLockStore))
        'QUEUE_UNIQUE_LOCK_STORE=${queue.uniqueLockStore}',
      if (pennant == 'array') 'PENNANT_STORE=array',
      for (final kept in _packageIsolateState(read, booted: false))
        if (kept.scope == StateScope.isolate) kept.setting,
    ];
  }

  /// Whether `HTTP_MAX_CONCURRENCY` reads [value]: bounds as the parent
  /// checks them.
  static bool _concurrencyReads(String value) {
    if (int.tryParse(value) != null) {
      return true;
    }
    try {
      HandlerConcurrency.parse(value).checkBounds('HTTP_MAX_CONCURRENCY');
      return true;
    } on Object {
      return false;
    }
  }

  /// What the parent of this child of `APP_PROCESSES` handed it.
  Map<String, String> _handed = const <String, String>{};

  /// The environment of this process, where a child of `APP_PROCESSES`
  /// finds what its parent handed it; a test replaces it.
  @visibleForTesting
  static Map<String, String> Function() processEnvironment = () =>
      Platform.environment;

  /// What a parent of `APP_PROCESSES` hands its children, as it writes
  /// it: what it sized, and what it was given on the command line
  /// (`APP_ISOLATES=0` serves in the process, as 1 does; embedded workers
  /// by the names [ApplicationBuilder.withEmbeddedWorker] takes, which an
  /// application that runs none need not register: the queue workers of
  /// Horizon).
  static final Map<String, RegExp> _handedFormats = {
    'APP_ISOLATES': RegExp(r'^[0-9]{1,18}$'),
    'DB_POOL_SIZE': RegExp(r'^[1-9][0-9]{0,17}$'),
    'SERVER_EMBED_QUEUE': RegExp(r'^(true|false)$'),
    'SERVER_EMBED_SCHEDULER': RegExp(r'^(true|false)$'),
    'SERVER_EMBED_WORKERS': RegExp(
      r'^([a-z0-9][a-z0-9_-]*(,[a-z0-9][a-z0-9_-]*)*)?$',
    ),
    // Queue names, `,`, `;` and `*N`, as EmbeddedQueueWorkers writes them.
    EmbeddedQueueWorkers.variable: RegExp(r'^[^\x00-\x1f\x7f]{0,4096}$'),
    'HTTP_MAX_IN_FLIGHT': RegExp(r'^[0-9]{1,18}$'),
    'HTTP_MAX_QUEUE_DELAY': RegExp(r'^[0-9]{1,18}ms$'),
    'HTTP_MAX_CONCURRENCY': RegExp(
      r'^(off|[0-9]{1,18}|auto(:[0-9]{1,18}-[0-9]{1,18})?)$',
    ),
  };

  /// The line a server logs when it starts ([ServerSizing.describe]), with
  /// the pool the default connection really opens: one that
  /// [ApplicationBuilder.withDatabaseConnection] sets wins over
  /// `DB_POOL_SIZE`. Null when nothing was sized.
  String? describeServerSizing() {
    final sizing = _serverSizing;
    if (sizing == null) {
      return null;
    }
    final db = config.section<DatabaseConfig>();
    final connection = db.connections[db.defaultConnection];
    int? pool;
    if (connection != null &&
        DatabaseConfig.pooledDrivers.contains(connection.driver)) {
      try {
        pool =
            DatabaseConfig.poolSizeOption(
              connection.options['pool'],
              connection: db.defaultConnection,
            ) ??
            10;
      } on ConfigException {
        pool = null;
      }
    }
    return sizing.describe(defaultPool: pool);
  }

  /// The environment a parent of `APP_PROCESSES` hands its children, as
  /// JSON (`DARAVEL_PROCESS_OVERRIDES`).
  /// [children] as JSON for `DARAVEL_PROCESS_OVERRIDES`, once it reads
  /// as a child reads it: refused here rather than by every child, which
  /// the supervisor would start again and again.
  String _handedToChildren(Map<String, String> children) {
    final json = jsonEncode(children);
    try {
      _handedByParent(json);
    } on ConfigException catch (error) {
      throw ConfigException(
        'The processes of APP_PROCESSES cannot be started with these '
        'options: ${error.message}',
      );
    }
    return json;
  }

  Map<String, String> _handedByParent(String? json) {
    if (json == null || json.isEmpty) {
      return const <String, String>{};
    }
    Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      decoded = null;
    }
    // Its values are not repeated: only these keys are read, but a wrong
    // value could be anything.
    if (decoded is! Map<String, Object?> ||
        !decoded.values.every((value) => value is String)) {
      throw const ConfigException(
        'DARAVEL_PROCESS_OVERRIDES must be a JSON object of strings, as the '
        'parent of APP_PROCESSES writes it.',
      );
    }
    final unknown = decoded.keys.where(
      (key) => !_handedFormats.containsKey(key),
    );
    if (unknown.isNotEmpty) {
      throw ConfigException(
        'DARAVEL_PROCESS_OVERRIDES names ${unknown.join(', ')}, which the '
        'parent of APP_PROCESSES does not hand its children.',
      );
    }
    final handed = decoded.cast<String, String>();
    for (final MapEntry(:key, :value) in handed.entries) {
      if (!_handedFormats[key]!.hasMatch(value) ||
          (key == 'HTTP_MAX_CONCURRENCY' && !_concurrencyReads(value))) {
        throw ConfigException(
          'DARAVEL_PROCESS_OVERRIDES has a value of $key that the parent of '
          'APP_PROCESSES does not write.',
        );
      }
    }
    return handed;
  }

  /// What `APP_ISOLATES=auto` and `DB_POOL_SIZE=auto` stood for at boot;
  /// null when neither was `auto`, and before [boot]. Its
  /// [ServerSizing.environment] is in [env] in their place.
  ServerSizing? get serverSizing => _serverSizing;
  ServerSizing? _serverSizing;

  /// [planServerSizing] for [env], before the configuration is built,
  /// from the environment alone: the processes, the embedded isolates and
  /// `HASH_CONCURRENCY` read from it, the driver of the default connection
  /// and a pool in `DB_URL` as `DB_*` configure them. What
  /// [ApplicationBuilder.withConfig], [ApplicationBuilder.withDatabaseConnection]
  /// or a provider make of them is not seen: a server with `auto` runs as
  /// one with the numbers it logs in its environment. A value that cannot
  /// be read counts as 1; the configuration refuses it after this.
  ServerSizing? _planSizing(Env env) {
    bool auto(String? value) =>
        value?.trim().toLowerCase().startsWith('auto') ?? false;
    final isolates = env.maybeString('APP_ISOLATES');
    final pool = env.maybeString('DB_POOL_SIZE');
    // A server reads an unset APP_ISOLATES as auto.
    final unset = isolates?.trim().isEmpty ?? true;
    final autoIsolates = auto(isolates) || (unset && _sizesServer);
    if (!autoIsolates && !auto(pool)) {
      return null;
    }
    // Neither reads a number from `auto`.
    final read = env.overriddenBy(const {
      'APP_ISOLATES': '1',
      'DB_POOL_SIZE': '10',
    });
    final db = DatabaseConfig.fromEnv(read, basePath: basePath);
    final hash = HashConfig.fromEnv(read);
    final url = read.maybeString('DB_URL') ?? '';
    int number(String key) =>
        int.tryParse(read.maybeString(key)?.trim() ?? '') ?? 1;
    return planServerSizing(
      isolates: isolates,
      pool: pool,
      server: _sizesServer,
      // A child of APP_PROCESSES runs with APP_PROCESSES=1: its share is
      // its parent's.
      processes: read.has('DARAVEL_PROCESS_INDEX')
          ? number('DARAVEL_PROCESS_COUNT')
          : number('APP_PROCESSES'),
      embedded: hash.embeddedIsolates,
      hashing: hash.concurrency ?? 1,
      processors: usableProcessors,
      memory: usableMemory,
      budget: isolateRunBudget(_sizingVmArguments),
      sqlite: db.connections[db.defaultConnection]?.driver == 'sqlite',
      urlPool:
          url.isNotEmpty &&
          (Uri.tryParse(url)?.queryParameters.containsKey('pool') ?? false),
      // Only a number of isolates to choose is held: with a number set,
      // the checks of withIsolateState are not asked before boot.
      isolateState: autoIsolates ? _isolateScopedInEnv(read) : const [],
    );
  }

  ({String path, bool auth, bool debug})? _broadcastingOnly;
  bool _restartRequested = false;

  /// Before [boot]: serves only the Pusher server of
  /// [ApplicationBuilder.withBroadcasting] (`/app/{key}` and `/apps/{id}/*`
  /// under [path], and `/broadcasting/auth` when [auth]), the health probes
  /// (`/up`, `/up/ready`) and `/metrics`: a WebSocket server of its own, as
  /// `dartisan reverb:start` runs. The application's routes, the routes of
  /// its providers, static files and `withUpstream` are not served; [router]
  /// still holds them, for `route:list`. With [debug] every frame is logged
  /// at `info`, signatures masked ([PusherFrameLog]).
  void serveBroadcastingOnly({
    String path = '',
    bool auth = false,
    bool debug = false,
  }) {
    if (_booting != null) {
      throw StateError('serveBroadcastingOnly() must be called before boot.');
    }
    final trimmed = path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : path;
    if (trimmed.isNotEmpty && !trimmed.startsWith('/')) {
      throw ArgumentError.value(path, 'path', 'must start with /');
    }
    _broadcastingOnly = (path: trimmed, auth: auth, debug: debug);
  }

  BroadcastAppProvider? _broadcastApps;

  /// `withBroadcasting(apps:)`, else the provider of
  /// [ApplicationBuilder.withBroadcastApps] (made once), else null.
  BroadcastAppProvider? _broadcastAppProvider() {
    if (_builder._broadcasting == null) {
      return null;
    }
    final factory = _builder._broadcastApps;
    return _builder._broadcasting?.apps ??
        (factory == null ? null : _broadcastApps ??= factory(container));
  }

  /// Whether [serveBroadcastingOnly] was called.
  bool get servesBroadcastingOnly => _broadcastingOnly != null;

  /// The configuration checks [boot] runs besides `ConfigValidator`'s
  /// defaults: the database's, the mail's, the cache's, the queue's, that of
  /// the drivers' names and those packages registered with
  /// [ApplicationBuilder.withConfigCheck]. `dartisan doctor` runs them too.
  List<ConfigCheck> get configChecks => List.unmodifiable([
    DatabaseConfig.check,
    MailConfig.check,
    _checkCacheLimits,
    _checkQueueConfig,
    _checkDriverNames,
    ..._builder._configChecks,
  ]);

  /// Of the [CacheConfig] in force, from `.env` or written in Dart: a store
  /// below 0 fails every write, and a denylist of 0 entries keeps no revoked
  /// token.
  static Iterable<ConfigIssue> _checkCacheLimits(
    Env env,
    ConfigRepository config,
  ) {
    final cache = config.section<CacheConfig>();
    return [
      for (final (name, value, least) in [
        ('CACHE_MAX_ENTRIES (maxEntries)', cache.maxEntries, 0),
        (
          'CACHE_PROCESS_MAX_ENTRIES (processMaxEntries)',
          cache.processMaxEntries,
          0,
        ),
        (
          'JWT_DENYLIST_MAX_ENTRIES (jwtDenylistMaxEntries)',
          cache.jwtDenylistMaxEntries,
          1,
        ),
      ])
        if (value < least)
          ConfigIssue(
            ConfigIssueLevel.error,
            '$name must be $least or more, got $value.',
          ),
    ];
  }

  /// Warns of a cache store, a queue connection or a mail transport that
  /// nothing has registered: only the first request that uses it would tell.
  /// Of the booted application, which has what its providers registered.
  Iterable<ConfigIssue> _checkDriverNames(Env env, ConfigRepository config) {
    final cache = config.section<CacheConfig>();
    ConfigIssue? unknown(
      String setting,
      String? name,
      Set<String> known,
      Iterable<String> Function() registered, [
      String then = 'what uses it fails',
    ]) {
      if (name == null || known.contains(name)) {
        return null;
      }
      final Iterable<String> names;
      try {
        // A provider may have extended the manager. Only for such a name is
        // it made here.
        names = registered();
      } on Object {
        return null; // One that cannot be built says so where it is used.
      }
      return names.contains(name)
          ? null
          : ConfigIssue(
              ConfigIssueLevel.warning,
              '$setting=$name is not defined (${names.join(', ')}): $then.',
            );
    }

    final stores = {
      ...const ['process', 'memory', 'array', 'file', 'database'],
      ..._builder._cacheStores.keys,
    };
    final mails = {
      ...const ['smtp', 'log', 'array'],
      ..._builder._mailTransports.keys,
    };
    Iterable<String> cacheStores() => container.make<CacheManager>().storeNames;
    return [
      ?unknown('CACHE_STORE', cache.defaultStore, stores, cacheStores),
      ?unknown(
        'CACHE_LIMITER',
        cache.limiter,
        stores,
        cacheStores,
        'each server counts its rate limits by itself',
      ),
      ?unknown(
        'QUEUE_CONNECTION',
        config.section<QueueConfig>().defaultConnection,
        {
          ...const ['sync', 'memory', 'database'],
          ..._builder._queueDrivers.keys,
        },
        () => container.make<QueueManager>().connectionNames,
      ),
      ?unknown(
        'MAIL_MAILER',
        config.section<MailConfig>().mailer,
        mails,
        () => mails,
      ),
    ];
  }

  /// Warns when the database queue keeps unique-job locks where separate
  /// `queue:work` processes cannot release them: in a store that not every
  /// server shares, or that cannot be built. Of the booted application.
  Iterable<ConfigIssue> _checkQueueConfig(Env env, ConfigRepository config) {
    final queue = config.section<QueueConfig>();
    if (queue.defaultConnection != 'database' ||
        _storeIsShared(
          queue.uniqueLockStore,
          instances: true,
          locks: true,
          unknown: false,
        )) {
      return const [];
    }
    return [
      ConfigIssue(
        ConfigIssueLevel.warning,
        'QUEUE_UNIQUE_LOCK_STORE=${queue.uniqueLockStore} with '
        'QUEUE_CONNECTION=database: a `dartisan queue:work` process cannot '
        'release unique-job locks taken by the server, so a unique job is not '
        'dispatched again until its lock expires. Use the database store '
        '(the default), or run the worker with `serve --embed-queue`.',
      ),
    ];
  }

  /// Stops serving to be started again (`reverb:restart`): the server
  /// drains as at shutdown and [serve] returns. A worker isolate of the
  /// supervisor is then spawned again at once, without counting as a
  /// crash; a server of one isolate ends, for its process manager to start
  /// it again (as Laravel's `reverb:restart`).
  Future<void> restart() async {
    _restartRequested = true;
    await _engine?.stop();
  }

  /// Whether [restart] was called.
  bool get restartRequested => _restartRequested;

  /// Boots the application exactly once (safe to call concurrently). Boot
  /// runs with this container as [Container.current], so facades work in
  /// providers, bindings and routing callbacks.
  ///
  /// A boot that fails releases what it had started, as [shutdown] does
  /// (the providers that booted, in reverse order, then the hooks of
  /// [ApplicationBuilder.withShutdown] and the framework's own
  /// connections), and then throws the error that stopped it. A failure of
  /// that release is logged. It is waited for ten seconds, and each step
  /// left after them for half a second more; what takes longer is left
  /// behind. An application that did not boot cannot be booted again: build
  /// another.
  Future<void> boot() => (_booting ??= SharedResult<void>(_bootBound)).value;

  Future<void> _bootBound() => runZoned(
    () => container.runBound<Future<void>>(() async {
      try {
        await _boot();
      } on _StoppedBeforeBooted catch (error) {
        // Not a failure: a shutdown like any other, which waits for what
        // still writes. Who asked for it gets its result ([shutdown]).
        onStartFailed?.call(error);
        await _release();
        rethrow;
      } on Object catch (error) {
        onStartFailed?.call(error);
        await _releaseFailedStart();
        rethrow;
      }
    }),
    zoneValues: {_bootKey: this},
  );

  /// Marks the zone of an application's boot, and that of its release, so
  /// that a [shutdown] called in one does not wait for itself.
  static const Symbol _bootKey = #daravelBooting;
  static const Symbol _releaseKey = #daravelReleasing;

  /// Whether this code is in a step of the boot under way, which waits for
  /// it. A callback that a provider registered in its `boot()` (a signal, a
  /// timer) stays in that zone, but once the provider has booted nothing
  /// waits for it any more.
  bool get _inBootStep => switch (Zone.current[_bootKey]) {
    final _ProviderBoot boot => identical(boot.app, this) && !boot.over,
    final booting => identical(booting, this),
  };

  /// Whether [shutdown] was called: a boot under way stops at its next step.
  bool _stopRequested = false;

  void _checkNotStopped() {
    if (_stopRequested) {
      throw _StoppedBeforeBooted();
    }
  }

  /// The shutdown timeout: [given] by the code, else `SHUTDOWN_TIMEOUT`.
  Duration _shutdownTimeout(Duration? given) {
    if (given != null) {
      return given;
    }
    final unset = const ServeOptions().shutdownTimeout;
    if (!_hasLogger) {
      // The boot has not read the environment yet.
      return unset;
    }
    try {
      return env.duration('SHUTDOWN_TIMEOUT', unset);
    } on Object {
      // Refused by the server once it has booted.
      return unset;
    }
  }

  /// What stops this application while it starts, on its own or under
  /// [serveWith] ([StartStop]); [given] is the shutdown timeout that the
  /// code set, which the environment does not change.
  StartStop _startStop({Duration? given}) => StartStop(
    stop: (why) {
      if (_hasLogger) {
        // Bound, as each line of the log here: until the boot has ended this
        // container is no root for the facades in a handler.
        container.runBound(() => logger.info('$why, stopping...'));
      }
      // Booted and not serving yet: the start sees that it was asked, and
      // releases in its own order.
      if (!_booted || _engine != null) {
        shutdown().ignore();
      }
    },
    within: () => _shutdownTimeout(given),
    onOverdue: _reportOverdue,
  );

  /// Says that the stop of a start took longer than [within], and gives the
  /// log a second to write what it holds; the process exits then.
  Future<void> _reportOverdue(Duration within) async {
    if (!_hasLogger) {
      return;
    }
    final message =
        'The start did not end within the ${within.inMilliseconds / 1000}s '
        'of SHUTDOWN_TIMEOUT after it was asked to stop; the process exits '
        'without releasing the rest.';
    const limit = Duration(seconds: 1);
    if (_logClosing case final closing?) {
      // The release has come as far as the log, which takes nothing more,
      // and reports how that ends.
      _writeToStderr(message);
      await closing.done.timeout(limit, onTimeout: () {});
      return;
    }
    try {
      container.runBound(() => logger.warning(message));
      await _closeLog().timeout(limit, onTimeout: () {});
    } on Object catch (error, stackTrace) {
      _reportReleaseFailure('the logger', error, stackTrace, logClosed: true);
    }
  }

  /// Called with the error of a start that failed (the boot, or [serve]
  /// before it served), before what the start opened is released: a worker
  /// isolate tells its supervisor, which does not know how long that takes.
  @internal
  void Function(Object error)? onStartFailed;

  /// How long the release after a failed start is waited for, so that a
  /// connection that does not close cannot hide why it failed.
  @visibleForTesting
  Duration failedStartTimeout = const Duration(seconds: 10);

  /// The release after a start that failed: bounded, and it never throws,
  /// so that the caller gets the error of the start.
  Future<void> _releaseFailedStart() => _release(within: failedStartTimeout);

  /// The providers whose boot completed, in that order, until they are
  /// shut down.
  final List<ServiceProvider> _bootedProviders = <ServiceProvider>[];

  /// [boot], in [guard]'s zone when this call is the one that starts it:
  /// what providers start at boot is then guarded once serving.
  Future<void> _bootGuarded(ServeGuard guard) =>
      (_booting ??= guard.zone.run<SharedResult<void>>(
        () => SharedResult(_bootBound),
      )).value;

  /// Why [serve] did not start, once it was refused.
  Object? _serveFailure;

  bool _inspecting = false;

  /// Whether this application was booted with [bootForInspection].
  bool get inspecting => _inspecting;

  /// Boots the application for tooling that only reads its registrations
  /// (routes, abilities, guards, limiters: `dartisan names:sync`): as
  /// [boot], except that the metrics publisher does not start and every
  /// attempt to open a database connection throws a [StateError] saying
  /// why. A provider that uses the database while booting therefore fails
  /// with that error instead of connecting. Shut the application down
  /// afterwards, as after [boot].
  ///
  /// The metrics publisher is the only timer [boot] itself starts. The
  /// scheduler, queue workers, Horizon, Reverb, the coordinator and
  /// replication start in `serve` or their own commands, never in a boot,
  /// so an inspected application leaves no timer, socket or isolate
  /// running once shut down.
  Future<void> bootForInspection() {
    if (_booting != null && !_inspecting) {
      throw StateError('The application is already booted to run.');
    }
    _inspecting = true;
    return boot();
  }

  Future<void> _boot() async {
    _checkNotStopped();
    final loaded = await Env.load(
      basePath: basePath,
      overrides: <String, String>{..._builder._envOverrides, ..._envOverrides},
      decrypt: (contents, key) => EnvironmentEncrypter(key).decrypt(contents),
    );
    // A child of APP_PROCESSES: what its parent sized and was given on the
    // command line wins, also over withEnv (which wins over the
    // environment the parent gives it).
    // Read from the environment of the process, not from .env or withEnv.
    final process = processEnvironment();
    final handed = _handed = process.containsKey('DARAVEL_PROCESS_INDEX')
        ? _handedByParent(process['DARAVEL_PROCESS_OVERRIDES'])
        : const <String, String>{};
    final sized = loaded.overriddenBy(handed);
    // Before anything reads them: every reader sees numbers.
    final sizing = _serverSizing = _planSizing(sized);
    env = sizing == null ? sized : sized.overriddenBy(sizing.environment);
    final loggingConfig = LoggingConfig.fromEnv(env);
    logger = Logger.fromConfig(
      loggingConfig,
      basePath: basePath,
      minimumLevel: _builder._logLevel,
      // The main isolate says it, for its workers too.
      warnOfMissing: !_supervised,
    );
    _hasLogger = true;
    exceptions.logger = logger;

    config = ConfigRepository()
      ..onUndefinedKey = ((key, limitReached) {
        logger.warning(
          'Config: [$key] is defined by no configuration section, so '
          'Config.get returned the fallback. Read an environment variable '
          "with env('NAME'), or register a section with withConfig."
          '${limitReached ? ' ${ConfigRepository.undefinedKeyLimit} keys '
                    'were checked; further undefined keys are not '
                    'reported.' : ''}',
        );
      })
      ..register(AppConfig.fromEnv(env))
      ..register(
        DatabaseConfig.fromEnv(env, basePath: basePath).withConnections({
          for (final MapEntry(:key, :value)
              in _builder._databaseConnections.entries)
            key: value(env),
        }),
      )
      ..register(HashConfig.fromEnv(env))
      ..register(AuthConfig.fromEnv(env))
      ..register(CacheConfig.fromEnv(env))
      ..register(QueueConfig.fromEnv(env))
      ..register(loggingConfig)
      ..register(StorageConfig.fromEnv(env))
      ..register(MailConfig.fromEnv(env))
      ..register(BroadcastConfig.fromEnv(env))
      ..register(MetricsConfig.fromEnv(env))
      ..register(LiveDoctorConfig.fromEnv(env));
    for (final register in _builder._configFactories) {
      register(env, config);
    }
    final appConfig = config.section<AppConfig>();
    exceptions.debug = appConfig.debug;

    final validator = ConfigValidator(
      // That of the queue asks a store, which is there at the end.
      extraChecks: [
        AuthConfig.check,
        HashConfig.check,
        DatabaseConfig.check,
        MailConfig.check,
        _checkCacheLimits,
        ..._builder._configChecks,
      ],
    );
    for (final issue in validator.validateOrThrow(env, config)) {
      logger.warning('Config: ${issue.message}');
    }

    final auth = AuthManager(
      config.section<AuthConfig>(),
      appKey: env.maybeString('APP_KEY'),
      onConfigWarning: (message) => logger.warning('Config: $message'),
      // A revoked JWT is refused on every isolate (and every machine with
      // a shared store), not only on the one that handled the logout.
      // In a store of the isolate, or the `process` store, the ids get one of
      // their own on the coordinator: in the shared LRU cache, enough
      // application keys evicted them and revoked tokens came back (#169).
      jwtDenylist: CacheJwtDenylist(() {
        final cache = container.make<CacheManager>();
        final store = cache.store().store;
        if (store is! ProcessStore && store.scope != StateScope.isolate) {
          return store;
        }
        final channel = container.make<CoordinatorChannel>();
        final dedicated = switch (channel) {
          // A coordinator of the application's own may lack the service.
          LocalCoordinatorChannel(:final coordinator) =>
            coordinator.service(ProcessCacheService.jwtDenylistServiceName) !=
                null,
          _ => true,
        };
        return dedicated
            ? ProcessStore(
                channel,
                service: ProcessCacheService.jwtDenylistServiceName,
              )
            : cache.store('process').store;
      }, prefix: '${config.section<CacheConfig>().prefix}jwt_denylist:'),
    );
    final gate = AuthorizationGate(userResolver: auth.optionalUser);
    final channel =
        coordinator ??
        LocalCoordinatorChannel(
          _registerCoordinatorServices(
            createStandardCoordinator(
              jwtDenylistMaxEntries: config
                  .section<CacheConfig>()
                  .jwtDenylistMaxEntries,
              onWarning: logger.warning,
              processCacheMaxEntries: config
                  .section<CacheConfig>()
                  .processMaxEntries,
            ),
          ),
        );
    final events = EventDispatcher();
    final metrics = AppMetrics(
      MetricsRegistry(maxSeries: config.section<MetricsConfig>().maxSeries),
      channel: channel,
    )..onWarning = logger.warning;
    // dartisan doctor --live (#448): only when DOCTOR_LIVE_TOKEN is set.
    if (config.section<LiveDoctorConfig>().enabled) {
      final doctor = _liveDoctor = LiveDoctor(channel: channel);
      logger.addHandler(doctor.errors);
    }
    // The pools' waits cost a measure of each query on PostgreSQL: taken
    // only while /metrics shows them, from the first connection on.
    if (config.section<MetricsConfig>().enabled) {
      container.instance<PoolWaitMetrics>(
        PoolWaitMetrics((connection) {
          final series = AppMetrics.poolWait(metrics.registry, connection);
          return (waited) => series.observe(waited.inMicroseconds / 1e6);
        }),
      );
    }
    events
      ..listen<JobProcessed>((_) => metrics.jobs.inc({'status': 'processed'}))
      ..listen<JobExceptionOccurred>(
        (e) =>
            metrics.jobs.inc({'status': e.willRetry ? 'released' : 'errored'}),
      )
      ..listen<JobFailed>((_) => metrics.jobs.inc({'status': 'failed'}))
      ..listen<JobPushFailedAfterCommit>(
        (e) =>
            metrics.afterCommitPushFailures.inc({'connection': e.connection}),
      );
    // The framework's own jobs (queued mail and notifications) first.
    final jobs = JobRegistry([
      SendQueuedMail.definition,
      SendQueuedNotification.definition,
      ..._builder._jobs,
    ]);
    // Laravel's `app.schedule_timezone`; tasks without their own zone use it.
    final scheduleZone = env.maybeString('SCHEDULE_TIMEZONE') ?? '';
    final schedule = Schedule(
      timezone: scheduleZone.isEmpty ? null : scheduleZone,
    );
    final cacheConfig = config.section<CacheConfig>();
    final limiterStore = cacheConfig.limiter;
    // One warning a second at most: when the coordinator is saturated every
    // attempt fails, and a line per attempt would add to the overload
    // (`coordinator_call_timeouts_total` counts them all).
    final limiterWarning = ThrottledReporter(
      (error, skipped) => logger.warning(
        'Rate limiter could not count an attempt, or read or clear a count, '
        'in its store (this server counts by itself meanwhile; a limit that '
        'fails closed refuses): $error'
        '${skipped == 0 ? '' : ' ($skipped more since the last warning)'}',
      ),
    );
    final rateLimiter = RateLimiter(
      store: limiterStore == null || limiterStore == 'process'
          ? ProcessRateLimitStore(channel, onError: limiterWarning.call)
          // CACHE_LIMITER=database (or another store): limits shared
          // wherever that store is.
          : CacheRateLimitStore(
              () => container.make<CacheManager>().store(limiterStore).store,
              prefix: '${cacheConfig.prefix}rate_limiter:',
              onError: limiterWarning.call,
              fallback: ProcessRateLimitStore(channel),
            ),
    );
    final ids = IdParsers();
    for (final configure in _builder._idsConfigs) {
      configure(ids);
    }
    container
      ..instance<Application>(this)
      ..instance<IdParsers>(ids)
      ..instance<Env>(env)
      ..instance<ConfigRepository>(config)
      ..instance<Logger>(logger)
      // Work started outside requests (runDetached): its errors to the
      // log, with no request context; stopped at shutdown.
      ..instance<DetachedTasks>(
        DetachedTasks(
          onError: (name, error, stackTrace) => logger.error(
            'Detached task $name failed',
            error: error,
            stackTrace: stackTrace,
          ),
          // Interrupted by the shutdown: expected.
          onStopError: (name, error, _) => logger.debug(
            'Detached task $name stopped by the shutdown: $error',
          ),
        ),
      )
      ..instance<LockExtensions>(LockExtensions())
      ..instance<Router>(router)
      ..instance<MiddlewareRegistry>(middleware)
      ..instance<ExceptionHandler>(exceptions)
      ..singleton<DatabaseManager>((c) {
        final dispatcher = c.make<EventDispatcher>();
        final manager =
            DatabaseManager(
              c.make<ConfigRepository>().section<DatabaseConfig>(),
              logger: c.make<Logger>(),
              drivers: _builder._databaseDrivers,
            )..listenTransactions((event) {
              // `database` may not import `events`, so this is where they meet.
              final Future<void> sent = switch (event) {
                DbTransactionBeginning() => dispatcher.dispatch(
                  TransactionBeginning(
                    event.connectionName,
                    depth: event.depth,
                    poolWait: event.poolWait,
                  ),
                ),
                DbTransactionCommitted() => dispatcher.dispatch(
                  TransactionCommitted(
                    event.connectionName,
                    depth: event.depth,
                    elapsed: event.elapsed,
                  ),
                ),
                DbTransactionRolledBack() => dispatcher.dispatch(
                  TransactionRolledBack(
                    event.connectionName,
                    depth: event.depth,
                    elapsed: event.elapsed,
                    error: event.error,
                  ),
                ),
              };
              // Nobody waits for them, and the transaction goes on.
              unawaited(
                sent.catchError((Object error) {
                  c.make<Logger>().warning(
                    'A listener of a transaction event failed: $error',
                  );
                }),
              );
            });
        if (config.section<AppConfig>().debug) {
          // The queries of each request, for the APP_DEBUG error page.
          manager.listen(DebugQueryLog.record);
        }
        return manager;
      })
      ..singleton<Migrator>(
        (c) => Migrator(c.make<DatabaseManager>(), _builder._migrations),
      )
      ..instance<SeederRegistry>(SeederRegistry(_builder._seeders))
      ..instance<ModelRegistry>(ModelRegistry(_builder._models))
      ..instance<Translator>(_translator())
      ..singleton<TranslationLines>((c) => c.make<Translator>())
      ..instance<DrainSignal>(drainSignal)
      ..singleton<FeatureManager>(
        (c) => FeatureManager(switch (env.string(
          'PENNANT_STORE',
          config.section<AppConfig>().env == 'testing' ? 'array' : 'database',
        )) {
          'array' => ArrayFeatureStore(),
          'database' => DatabaseFeatureStore(c.make<DatabaseManager>()),
          final other => throw ConfigException(
            'PENNANT_STORE must be array or database, not $other.',
          ),
        }),
      )
      ..singleton<Mailer>((c) {
        final mail = c.make<ConfigRepository>().section<MailConfig>();
        final custom = _builder._mailTransports[mail.mailer];
        final theme = _builder._mailTheme;
        return Mailer(
          mail,
          custom != null
              ? custom(mail)
              : switch (mail.mailer) {
                  'smtp' => SmtpTransport(mail),
                  'log' => LogTransport(c.make<Logger>()),
                  'array' => ArrayTransport(),
                  final other => throw ConfigException(
                    'MAIL_MAILER=$other is not a mail transport (smtp, log, '
                    'array, or one registered with withMailTransport).',
                  ),
                },
          theme: theme?.call(
            MailTheme(appName: mail.appName, appUrl: mail.appUrl),
          ),
        );
      })
      ..singleton<NotificationManager>(
        (c) => NotificationManager(
          c.make<DatabaseManager>(),
          c.make<Mailer>(),
          appName: config.section<AppConfig>().name,
          broadcaster: c.make<BroadcastManager>(),
          channels: _builder._notificationChannels,
        ),
      )
      ..singleton<HashManager>(
        (c) => HashManager(c.make<ConfigRepository>().section<HashConfig>())
          ..onRefusedHash = _refusedHashWarning(c)
          ..onHashAboveMemoryBound = _memoryBoundWarning(c),
      )
      ..singleton<Encrypter>((c) => _encrypter(c.make<Env>()))
      ..bind<StringEncrypter>((c) => c.make<Encrypter>())
      ..singleton<HttpClientFactory>((_) {
        final http = HttpClientFactory();
        // A line a minute at most: a full service refuses call after call,
        // and http_client_breaker_refused_total counts them.
        final full = ThrottledReporter(
          (refusal, skipped) => logger.warning(
            '$refusal'
            '${skipped == 0 ? '' : ' ($skipped more since the last warning)'}',
          ),
          interval: const Duration(minutes: 1),
        );
        http.breakers
          ..onChange = (service, state, message) {
            metrics.recordBreaker(service, state);
            final context = {'service': service, 'state': state.label};
            state == BreakerState.open
                ? logger.warning(message, context)
                : logger.info(message, context);
          }
          ..onRefused = (refusal) {
            metrics.recordBreakerRefusal(refusal);
            if (refusal.isFull) {
              full(refusal);
            }
          };
        return http;
      })
      ..instance<RateLimiter>(rateLimiter)
      ..instance<AuthorizationGate>(gate)
      ..instance<AuthManager>(auth)
      // `current_password` and `Rule::can`: the validation module asks
      // through its own interfaces; the auth module answers here.
      ..singleton<CurrentPasswordVerifier>(
        (c) =>
            _AuthCurrentPassword(c.make<AuthManager>(), c.make<HashManager>()),
      )
      ..singleton<AbilityChecker>(
        (c) => _GateAbilities(c.make<AuthorizationGate>()),
      )
      ..instance<CoordinatorChannel>(channel)
      ..singleton<Broadcaster>((c) => Broadcaster(c.make<CoordinatorChannel>()))
      ..singleton<BroadcastManager>((c) {
        final broadcasting = c
            .make<ConfigRepository>()
            .section<BroadcastConfig>();
        ChannelState? shared;
        BroadcastRelay? relay;
        final server = broadcasting.serverId ?? defaultBroadcastServerId();
        final driver = _builder._broadcastScaling[broadcasting.scalingDriver];
        final apps = _broadcastAppProvider();
        final serves = broadcasting.serves || apps != null;
        if (serves &&
            broadcasting.scaling &&
            broadcasting.scalingDriver != 'database') {
          if (driver == null) {
            throw ConfigException(
              'REVERB_SCALING_DRIVER=${broadcasting.scalingDriver} is not '
              'registered (withBroadcastScaling, or withRedis() from '
              'package:daravel_redis).',
            );
          }
          (state: shared, relay: relay) = driver(c, broadcasting, server);
        } else if (serves && broadcasting.scaling) {
          // Several servers: channel state and frames in the database.
          final state = DatabaseChannelState(
            c.make<DatabaseManager>(),
            server: server,
            // Per isolate: a crashed worker's connections stop counting.
            worker: Isolate.current.debugName,
            connection: broadcasting.scalingConnection,
          );
          shared = state;
          relay = DatabaseBroadcastRelay(
            c.make<DatabaseManager>(),
            state: state,
            connection: broadcasting.scalingConnection,
            poll: broadcasting.scalingPoll,
            onError: (error) =>
                c.make<Logger>().warning('Broadcast relay: $error'),
          );
        }
        return BroadcastManager(
          broadcasting,
          server: serves
              ? PusherServer(
                  broadcasting,
                  c.make<Broadcaster>(),
                  c.make<CoordinatorChannel>(),
                  state: shared,
                  relay: relay,
                  apps: apps,
                  onError: (message, error) =>
                      c.make<Logger>().warning('$message: $error'),
                  // Metrics by application, and this isolate's report to
                  // the coordinator for Pulse and the dashboard.
                  observer: PusherObservers([
                    _ReverbMetrics(metrics),
                    if (_broadcastingOnly?.debug ?? false)
                      PusherFrameLog(c.make<Logger>().info),
                    c.make<ReverbStats>(),
                  ]),
                )
              : null,
          http: c.make<HttpClientFactory>(),
          logger: c.make<Logger>(),
          database: c.tryMake<DatabaseManager>(),
          // A broadcast the coordinator could not take: counted, and told
          // to the application (BroadcastShed), the request going on.
          onShed: (shed) {
            metrics.recordBroadcastShed(shed.reason);
            unawaited(
              events.dispatch(shed).catchError((Object error) {
                c.make<Logger>().warning(
                  'A BroadcastShed listener failed: $error',
                );
              }),
            );
          },
        );
      })
      ..instance<EventDispatcher>(events)
      ..instance<AppMetrics>(metrics)
      ..singleton<ReverbStats>(
        (c) => ReverbStats(
          c.make<CoordinatorChannel>(),
          interval: c
              .make<ConfigRepository>()
              .section<BroadcastConfig>()
              .pulseIngestInterval,
        ),
      )
      ..instance<SlowClients>(
        SlowClients(onSlowClient: metrics.recordSlowClient),
      )
      ..instance<CompressionMetrics>(
        CompressionMetrics(metrics.recordUncompressed),
      )
      ..singleton<StorageManager>(
        (c) => StorageManager(
          c.make<ConfigRepository>().section<StorageConfig>(),
          basePath: basePath,
        ).withDefaultDisks(),
      )
      ..instance<JobRegistry>(jobs)
      ..instance<Schedule>(schedule)
      ..singleton<QueueManager>((c) => _buildQueue(c, events, jobs))
      // Laravel's BatchRepository: job_batches on the default connection.
      ..singleton<DatabaseBatchRepository>(
        (c) => DatabaseBatchRepository(c.make<DatabaseManager>()),
      )
      ..singleton<CacheManager>((c) {
        final manager =
            CacheManager.fromConfig(
                c.make<ConfigRepository>().section<CacheConfig>(),
                basePath: basePath,
                database: () => c.make<DatabaseManager>(),
                channel: channel,
              )
              ..events = EventDispatcherCacheSink(events)
              ..onRefreshError = (key, error, stack) =>
                  error is CacheTypeException
                  ? logger.warning(error.message)
                  : logger.error(
                      'Cache: the background refresh of [$key] failed; the '
                      'stale value is served until it succeeds.',
                      error: error,
                      stackTrace: stack,
                      context: {'key': key},
                    );
        for (final MapEntry(key: name, value: factory)
            in _builder._cacheStores.entries) {
          manager.extend(name, () => factory(c));
        }
        return manager;
      });

    if (appConfig.debug || appConfig.isTesting) {
      container.instance<DiscardedAttributes>(
        DiscardedAttributes(logger.warning),
      );
    }

    middleware
      ..aliasFactory('auth', AuthenticateMiddleware.new)
      ..aliasFactory('can', AuthorizeMiddleware.fromParams)
      ..aliasFactory('cache.headers', CacheHeadersMiddleware.fromParams)
      ..aliasFactory(
        'feature',
        (params) => EnsureFeaturesAreActive(
          params,
          debug: config.section<AppConfig>().debug,
        ),
      )
      ..aliasFactory(
        'throttle',
        (params) => ThrottleMiddleware.fromParams(
          params,
          limiter: rateLimiter,
          userKeyResolver: (_) => _currentUserId(auth),
        ),
      );

    for (final configure in _builder._middlewareConfigs) {
      configure(middleware);
    }
    if (middleware.methodOverride) {
      // Last of the global stack: the body limits come first. With an
      // upstream, a form it reads must still be forwarded as it came.
      middleware.use([
        MethodOverrideMiddleware(
          keepRawBody: _builder._upstream != null,
          // The kernel exists by the time a request comes.
          router: () => kernel.router,
          defaultTimeout: () => kernel.defaultTimeout,
        ),
      ]);
    }
    // `dartisan down`: answer 503 except for the health probes. The cache
    // store is resolved at the first request, once providers have run.
    final health = _builder._routing?.health;
    middleware.prepend(
      PreventRequestsDuringMaintenance.using(
        appConfig.maintenanceDriver == 'file'
            ? maintenanceMode
            : _DeferredMaintenanceMode(
                () => maintenanceMode,
                () => container.make<Logger>(),
              ),
        except: {
          if (health != null) ...{
            health,
            '${health == '/' ? '' : health}/ready',
          },
        },
      ),
    );
    // Trusted proxies (TRUSTED_PROXIES, or middleware.trustProxies) come
    // before maintenance mode and the application's own middleware, as in
    // Laravel; one the application mounts itself is not doubled, and one a
    // service provider mounts while booting, after this, is the only one
    // that applies (the automatic one steps aside at the first request).
    final trustProxies = TrustProxiesMiddleware.fromConfig(
      env,
      at: middleware.trustedProxies,
      headers: middleware.trustedHeaders,
    );
    if (trustProxies != null &&
        !middleware.global.any((m) => m is TrustProxiesMiddleware)) {
      middleware.prepend(
        TrustProxiesMiddleware.automatic(
          trustProxies,
          () => middleware.orderedGlobal,
        ),
      );
    }
    final metricsConfig = config.section<MetricsConfig>();
    if (metricsConfig.enabled) {
      middleware.prepend(MetricsMiddleware(metrics));
      if (!_inspecting) {
        _metricsTimer = metrics.startPublishing();
      }
    }
    // dartisan doctor --live: ahead of routing and of every other
    // middleware (maintenance mode included). No route: a request it does
    // not answer goes on as one for a path nothing serves, whatever its
    // method, so no 405 or Allow tells the endpoint is there.
    if (_liveDoctor != null) {
      middleware.prepend(FunctionalMiddleware(_liveDoctorGate));
    }
    // The change of the breaker is logged, not every call it refuses.
    exceptions.dontReport<HttpBreakerException>();
    _builder._exceptionsConfig?.call(exceptions);

    for (final configure in _builder._bindings) {
      configure(container);
    }
    if (_inspecting) {
      // Before any provider boots, so one that queries at boot is told.
      container.make<DatabaseManager>().refuseConnections(
        'the application was booted for inspection (bootForInspection, '
        'used by dartisan names:sync), which reads its '
        'registrations and opens no connection; a provider or binding '
        'used the database while booting',
      );
    }
    for (final provider in _builder._providers) {
      _checkNotStopped();
      await provider.register(container);
    }
    for (final provider in _builder._providers) {
      if (provider is DeferredServiceProvider) {
        continue;
      }
      _checkNotStopped();
      final boot = _ProviderBoot(this);
      try {
        await runZoned<FutureOr<void>>(
          () => provider.boot(container),
          zoneValues: {_bootKey: boot},
        );
      } finally {
        boot.over = true;
      }
      _bootedProviders.add(provider);
    }

    for (final configure in _builder._authConfigs) {
      configure(auth);
    }
    for (final configure in _builder._eventsConfigs) {
      configure(events);
    }
    for (final configure in _builder._jobsConfigs) {
      configure(jobs);
    }
    for (final define in _builder._scheduleConfigs) {
      define(schedule);
    }
    events.afterCommitHook = (callback) =>
        container.make<DatabaseManager>().afterCommit(callback);
    events.queuePusher = (Job job) => container.make<QueueManager>().push(job);
    events.beforeQueued = () =>
        container.make<DatabaseManager>().holdForNextEvent();
    events.broadcastHook = (event) async {
      if (event is ShouldBroadcast) {
        await container.make<BroadcastManager>().broadcast(event);
      }
    };
    for (final configure in _builder._policiesConfigs) {
      configure(gate);
    }
    for (final configure in _builder._rateLimitsConfigs) {
      configure(rateLimiter);
    }

    router.baseUrl = appConfig.url;
    final appKey = env.maybeString('APP_KEY');
    if (appKey != null && appKey.isNotEmpty) {
      final signer = UrlSigner.fromAppKey(
        appKey,
        // As `env.list` reads it, blank entries kept so that a position
        // is the one in the variable.
        previousKeys: (env.maybeString('APP_PREVIOUS_KEYS') ?? '')
            .split(',')
            .map((key) => key.trim()),
        signWithDecodedKey: env.boolean('SIGNED_URL_DECODED_KEY'),
        // The position, never the value: the log must not hold a key.
        onSkippedPreviousKey: (position) => logger.warning(
          'Config: APP_PREVIOUS_KEYS: key $position is neither "base64:" '
          'with 32 bytes nor 32 bytes as written, or is mostly zero bytes, '
          'so signed URLs do not accept it. Correct it, or remove it once no '
          'data encrypted with it is left.',
        ),
      );
      if (_allZeroBytes(appKey)) {
        logger.warning(
          'Config: APP_KEY is all zero bytes, so signed URLs do not verify; '
          'set a key with `dartisan key:generate`.',
        );
      }
      router.signer = signer;
      middleware.alias('signed', ValidateSignatureMiddleware(signer));
    }
    _registerRoutes();
    _registerStatic(appConfig);
    // Decided as the routes compile, and again by a compile after one that
    // failed.
    router.beforeCompile = _mountWebRoutes;
    router.compile(middleware);
    final only = _broadcastingOnly;
    final Router served;
    if (only == null) {
      served = router;
    } else {
      served = Router()
        ..baseUrl = router.baseUrl
        ..signer = router.signer;
      _registerBroadcastingOnly(served, only.path, auth: only.auth);
      served.compile(middleware);
    }
    // Read again by the middleware, for each large body: a value that is
    // no duration stops the boot instead.
    CompressResponseMiddleware.offloadWaitFromEnv(env);
    kernel =
        HttpKernel(
            router: served,
            middleware: middleware,
            exceptions: exceptions,
            logger: logger,
            multipartLimits: MultipartLimits.fromEnv(env),
            maxInputVars: Request.maxInputVarsFromEnv(env),
            jsonMaxDepth: Request.jsonMaxDepthFromEnv(env),
            jsonBodyLimit: BodyLimits.jsonFromEnv(env),
            formBodyLimit: BodyLimits.formFromEnv(env),
            requestIdTrustHeader: RequestId.trustHeaderFromEnv(env),
            cancelOnTimeout: CancelOnTimeout.fromEnv(env),
            onTimeout: (mode, waitingOn) =>
                container.make<AppMetrics>().recordTimeout(mode, waitingOn),
            onOverrun: (mode, overrun) =>
                container.make<AppMetrics>().recordOverrun(mode, overrun),
          )
          ..namesRoutes =
              appConfig.debug &&
              !appConfig.isProduction &&
              !appConfig.isTesting;
    container.instance<HttpKernel>(kernel);
    final upstream = _builder._upstream;
    if (upstream != null && only == null) {
      final url = upstream.url ?? env.maybeString('UPSTREAM_URL');
      if (url == null || url.isEmpty) {
        throw const ConfigException(
          'withUpstream() needs a URL: pass one or set UPSTREAM_URL.',
        );
      }
      final Uri upstreamUri;
      try {
        upstreamUri = Uri.parse(url);
      } on FormatException {
        // Configuration errors display the redacted URL.
        throw ConfigException('Malformed upstream URL: "${redactUrl(url)}".');
      }
      final proxy = UpstreamProxy(
        upstreamUri,
        preserveHost: upstream.preserveHost,
        stripResponseHeaders: upstream.stripResponseHeaders,
        timeout: upstream.timeout,
      );
      container.instance<UpstreamProxy>(proxy);
      kernel.unmatched = proxy.forward;
      final given = env.maybeString('UPSTREAM_SHADOW_SAMPLE')?.trim() ?? '';
      final sample =
          upstream.shadowSampleRate ??
          (given.isEmpty ? 0 : double.tryParse(given) ?? double.nan);
      // NaN is neither.
      if (!(sample >= 0 && sample <= 1)) {
        throw ConfigException(
          upstream.shadowSampleRate == null
              ? 'UPSTREAM_SHADOW_SAMPLE is a share from 0 to 1, such as 0.01, '
                    'not "$given".'
              : 'The shadow sample rate is a share from 0 to 1, not $sample.',
        );
      }
      if (sample > 0) {
        final dispatcher = container.make<EventDispatcher>();
        final runner = ShadowParityRunner(
          proxy,
          sampleRate: sample,
          maxConcurrency:
              upstream.shadowMaxConcurrency ??
              env.integer('UPSTREAM_SHADOW_MAX_CONCURRENCY', 4),
          ignoreKeys:
              upstream.shadowIgnoreKeys ??
              (env.maybeString('UPSTREAM_SHADOW_IGNORE_KEYS') ?? '')
                  .split(',')
                  .map((key) => key.trim())
                  .where((key) => key.isNotEmpty),
          except: upstream.shadowExcept,
          compare:
              upstream.shadowCompare ??
              switch (env.maybeString('UPSTREAM_SHADOW_COMPARE')) {
                null || '' || 'shape' => ShadowCompare.shape,
                'bytes' => ShadowCompare.bytes,
                final other => throw ConfigException(
                  'UPSTREAM_SHADOW_COMPARE is shape or bytes, not "$other".',
                ),
              },
          ignoreHeaders:
              upstream.shadowIgnoreHeaders ??
              ShadowParityRunner.defaultIgnoredHeaders,
          normalizeKeys: upstream.shadowNormalizeKeys,
          freshCookies:
              upstream.shadowFreshCookies ??
              switch (env.maybeString('UPSTREAM_SHADOW_FRESH_COOKIES')) {
                null || '' => ShadowParityRunner.defaultFreshCookies,
                final list =>
                  list
                      .split(',')
                      .map((name) => name.trim())
                      .where((name) => name.isNotEmpty)
                      .toSet(),
              },
          logger: logger,
          onDrift: (drift) => unawaited(dispatcher.dispatch(drift)),
        );
        kernel.observeRoute = runner.observe;
        final registry = container.make<AppMetrics>().registry;
        registry
          ..counter(
            'shadow_replays_dropped_total',
            'Shadow replays skipped because UPSTREAM_SHADOW_MAX_CONCURRENCY '
                'were already running.',
            collect: () => runner.dropped.toDouble(),
          )
          ..counter(
            'shadow_replays_failed_total',
            'Shadow replays the upstream did not answer (an error, a '
                'timeout or a body over the limit).',
            collect: () => runner.failed.toDouble(),
          );
      }
    }

    // Read at render time, from the managers this isolate has made: a
    // manager not made yet has nothing to show and is not made for it.
    container.make<AppMetrics>().watchResources(
      pools: () => container.resolved<DatabaseManager>()?.poolUsage() ?? {},
      caches: () => container.resolved<CacheManager>()?.statistics ?? {},
      health: () => _healthChecker.last,
    );

    _checkMaintenanceStore(appConfig);
    for (final issue in [
      ..._checkQueueConfig(env, config),
      ..._checkDriverNames(env, config),
    ]) {
      logger.warning('Config: ${issue.message}');
    }
    // Once, in the main isolate rather than in every worker. A test may
    // register a guard for its own routes only.
    if (!_supervised && !appConfig.isTesting) {
      if (auth.missingDefaultGuard case (:final title, :final advice)?) {
        logger.warning('Config: $title. $advice');
      }
    }
    _checkNotStopped();
    config.freeze();
    Container.pushRoot(container);
    _booted = true;
    if (!_holdsWorkers) {
      _holdsWorkers = true;
      Concurrency.holdForApplication();
    }
  }

  /// Whether this application holds the isolate's compute workers
  /// (`Concurrency.holdForApplication`), from its boot to its shutdown.
  bool _holdsWorkers = false;

  MaintenanceModeDriver? _maintenanceMode;

  /// Where maintenance mode is kept, chosen by `APP_MAINTENANCE_DRIVER`
  /// (Laravel's `$app->maintenanceMode()`): the `storage/framework/down`
  /// file of [basePath] ([FileBasedMaintenanceMode], `file`, the default),
  /// or the `APP_MAINTENANCE_STORE` cache store, the default store when it
  /// is empty ([CacheBasedMaintenanceMode], `cache`). The HTTP middleware
  /// and `dartisan down` / `up` use it. Read it after [boot].
  MaintenanceModeDriver get maintenanceMode =>
      _maintenanceMode ??= switch (config.section<AppConfig>()) {
        AppConfig(maintenanceDriver: 'cache', :final maintenanceStore) =>
          CacheBasedMaintenanceMode(
            container.make<CacheManager>().store(maintenanceStore),
          ),
        _ => FileBasedMaintenanceMode.at(basePath),
      };

  /// What the queue workers and the scheduler ask.
  late final _MaintenanceWatch _maintenanceWatch = _MaintenanceWatch(
    () => maintenanceMode,
    () => logger,
  );

  /// A boot with `APP_MAINTENANCE_DRIVER=cache` fails on a store that is
  /// not defined, instead of every request, and warns, outside `testing`,
  /// about a store in the process's own memory.
  void _checkMaintenanceStore(AppConfig appConfig) {
    if (appConfig.maintenanceDriver != 'cache') {
      return;
    }
    final cache = container.make<CacheManager>();
    final store = appConfig.maintenanceStore ?? cache.config.defaultStore;
    if (store != CacheManager.arrayStore && !cache.storeNames.contains(store)) {
      throw ConfigException(
        'APP_MAINTENANCE_STORE: the cache store [$store] that keeps '
        'maintenance mode is not defined (available: '
        '${cache.storeNames.join(', ')}). An empty APP_MAINTENANCE_STORE '
        'is the default store, CACHE_STORE.',
      );
    }
    if (!appConfig.isTesting && isVolatileStore(store)) {
      logger.warning(
        'Config: APP_MAINTENANCE_DRIVER=cache keeps maintenance mode in the '
        '[$store] cache store, which lives in this process (memory: in each '
        'isolate), so no other server sees it and dartisan down refuses '
        'it. Set APP_MAINTENANCE_STORE (or CACHE_STORE) to a store the '
        'servers share, such as database or redis.',
      );
    }
  }

  QueueManager _buildQueue(
    Container c,
    EventDispatcher events,
    JobRegistry jobs,
  ) {
    final queueConfig = c.make<ConfigRepository>().section<QueueConfig>();
    final db = c.make<DatabaseManager>();
    final cache = c.make<CacheManager>();
    // Failed jobs of the queues that outlive the process (database, or a
    // driver such as redis) go to `failed_jobs`, as in Laravel.
    final FailedJobProvider failed =
        const {'sync', 'memory'}.contains(queueConfig.defaultConnection)
        ? MemoryFailedJobProvider()
        : DatabaseFailedJobProvider(db, table: queueConfig.failedTable);
    final lockStore = cache.store(queueConfig.uniqueLockStore);
    // queue:restart and queue:pause run in a process of their own: with
    // the database queue, their signals need a store that outlives it and
    // that `queue:work` processes read. The file store does, on one machine,
    // without a table that workers would query on every loop.
    final signalStore = cache.store(
      queueConfig.signalStore ??
          (queueConfig.defaultConnection == 'database'
              ? 'file'
              : queueConfig.uniqueLockStore),
    );
    late final QueueManager manager;
    final processor = JobProcessor(
      registry: jobs,
      events: events,
      failedJobs: failed,
      container: c,
      logger: logger,
      debounceStore: () => lockStore,
      exceptionStore: () => lockStore,
      uniqueLockStore: () => lockStore,
    )..isAway = exceptions.isUnavailable;
    manager =
        QueueManager(
            config: queueConfig,
            registry: jobs,
            events: events,
            container: c,
            processor: processor,
            database: db,
            lockStore: lockStore,
            signalStore: signalStore,
            logger: logger,
            isDownForMaintenance: _maintenanceWatch.isDown,
          )
          ..extend('sync', SyncQueue.new)
          ..extend('memory', MemoryQueue.new)
          ..extend(
            'database',
            () => DatabaseQueue(
              db,
              table: queueConfig.table,
              retryAfter: queueConfig.retryAfter,
              onForeignJob: (queue, id, handler) => logger.warning(
                'Skipped a job pushed by another runtime (Laravel?) on queue '
                '[$queue]; give Daravel and Laravel workers separate queue '
                'names.',
                {'job_id': id, 'handler': handler},
              ),
              isKnownJob: jobs.has,
              logger: logger,
            ),
          );
    for (final MapEntry(key: name, value: factory)
        in _builder._queueDrivers.entries) {
      manager.extend(name, () => factory(c));
    }
    return manager;
  }

  /// A scheduler over the registered [Schedule] (`schedule:run/work`);
  /// [onResult] receives each result as it is known.
  Scheduler scheduler({
    ScheduleCommandRunner? commandRunner,
    void Function(TaskRunResult result)? onResult,
  }) => Scheduler(
    container.make<Schedule>(),
    environment: config.section<AppConfig>().env,
    events: container.make<EventDispatcher>(),
    queue: container.make<QueueManager>(),
    lockStore: container.make<CacheManager>().store(
      config.section<QueueConfig>().uniqueLockStore,
    ),
    commandRunner: commandRunner,
    logger: logger,
    container: container,
    signalStore: container.make<CacheManager>().store(),
    onResult: onResult,
    isDownForMaintenance: _maintenanceWatch.isDown,
  );

  /// The id a rate limit counts by, null for a guest.
  static Future<Object?> _currentUserId(AuthManager auth) async {
    final user = await auth.optionalUser();
    try {
      return user?.authIdentifier;
    } on StateError {
      return null; // A model not saved yet, as a test may act as.
    }
  }

  /// Whether [appKey] (`base64:` or as written) is all zero bytes, a
  /// placeholder [UrlSigner] does not verify with.
  static bool _allZeroBytes(String appKey) {
    const prefix = 'base64:';
    final List<int> bytes;
    try {
      bytes = appKey.startsWith(prefix)
          ? base64.decode(appKey.substring(prefix.length))
          : utf8.encode(appKey);
    } on FormatException {
      return false;
    }
    return bytes.every((byte) => byte == 0);
  }

  static Encrypter _encrypter(Env env) {
    final key = env.maybeString('APP_KEY');
    if (key == null || key.isEmpty) {
      throw const ConfigException(
        'APP_KEY is not set; Crypt needs it. Run `dartisan key:generate`.',
      );
    }
    return Encrypter.fromAppKey(
      key,
      previousKeys: env.list('APP_PREVIOUS_KEYS'),
      cipher: EncryptionCipher.parse(env.string('APP_CIPHER', 'AES-256-CBC')),
    );
  }

  /// The directories of [ApplicationBuilder.withStatic], scanned now and
  /// served by name; the registry is bound for `asset()` even without any.
  void _registerStatic(AppConfig appConfig) {
    final assets = StaticAssets();
    for (final entry in _builder._static) {
      final directory = p.isAbsolute(entry.directory)
          ? entry.directory
          : p.join(basePath, entry.directory);
      final files = StaticFiles(
        directory,
        prefix: entry.prefix,
        maxAge: entry.maxAge,
        rescan: entry.rescan ?? appConfig.env == 'local',
        buildDirectory: entry.buildDirectory,
      );
      try {
        files.scan();
      } on FileSystemException catch (error) {
        throw ConfigException(
          'withStatic(${entry.directory}): ${error.message} '
          '(${error.path}).',
        );
      }
      assets.directories.add(files);
      router
          .get(
            files.route,
            (request) =>
                files.serve(request, request.routeParams['path'] ?? ''),
          )
          .hasNothingFor = (params) =>
          !files.has(params['path'] ?? '');
    }
    container.instance<StaticAssets>(assets);
  }

  /// What [serveBroadcastingOnly] serves: the Pusher server under [path],
  /// the health probes and `/metrics`.
  void _registerBroadcastingOnly(
    Router target,
    String path, {
    required bool auth,
  }) {
    _registerBroadcastingRoutes(target, prefix: path, auth: auth);
    final health = _builder._routing?.health ?? '/up';
    target.get(health, _health);
    target.get('${health == '/' ? '' : health}/ready', _ready);
    final metricsConfig = config.section<MetricsConfig>();
    if (metricsConfig.enabled) {
      target.get(metricsConfig.path, _metrics);
    }
  }

  void _registerRoutes() {
    // Also without withRouting: a server may only serve broadcasting.
    _registerBroadcastingRoutes(router);
    final routing = _builder._routing;
    if (routing == null) {
      return;
    }
    final health = routing.health;
    if (health != null) {
      router.get(health, _health);
      router.get('${health == '/' ? '' : health}/ready', _ready);
    }
    final metricsConfig = config.section<MetricsConfig>();
    if (metricsConfig.enabled) {
      router.get(metricsConfig.path, _metrics);
    }
    // Live API reference (Laravel Scramble): local only unless API_DOCS.
    final appConfig = config.section<AppConfig>();
    if (env.boolean('API_DOCS', appConfig.env == 'local')) {
      final docs = env.filled('API_DOCS_PATH') ?? '/docs/api';
      router
          .get(docs, (_) => _apiDocsPage('$docs.json'))
          .name('daravel.api-docs');
      router
          .get('$docs.json', (_) => Response.json(_apiDocument()))
          .name('daravel.api-docs.json');
    }
    // Laravel's `Route::middleware('api')->prefix($apiPrefix)->group(...)`
    // and `Route::middleware('web')->group(...)`: each runs its group when
    // the application has registered one by now (withSession() registers
    // `web`), or what apiMiddleware / webMiddleware name instead.
    List<Object> groupOf(String name, List<Object>? given) =>
        given ??
        (middleware.groups.contains(name) ? <Object>[name] : const <Object>[]);
    final api = routing.api;
    if (api != null) {
      router.group(
        api,
        prefix: routing.apiPrefix,
        middleware: groupOf('api', routing.apiMiddleware),
      );
    }
    final web = routing.web;
    if (web != null) {
      final given = routing.webMiddleware;
      if (given != null) {
        router.group(web, middleware: given);
      } else {
        // Decided once every route is registered (_mountWebRoutes): a
        // then: callback may still change a web route, or register the
        // group.
        final first = router.routes.length;
        final before = Set<RouteEntry>.identity()
          ..addAll(router.fallbackRoutes);
        router.group(web);
        _webRoutes = (
          routes: router.routes.skip(first).toList(),
          fallbacks: [
            for (final route in router.fallbackRoutes)
              if (!before.contains(route)) route,
          ],
        );
      }
    }
    for (final extra in routing.then) {
      extra(router);
    }
  }

  /// The routes `withRouting(web:)` registered when [_mountWebRoutes]
  /// decides whether they run the `web` group; `null` otherwise.
  ({List<RouteEntry> routes, List<RouteEntry> fallbacks})? _webRoutes;

  /// Mounts the web routes in the `web` middleware group, unless one of
  /// them runs a middleware of the group itself: names `'web'`, a group
  /// that holds it, an alias entry of it with the same parameters, or the
  /// same instance (or one equal to it), and does not leave it out with
  /// withoutMiddleware; a route without methods, which never runs, does
  /// not count. The route compiler decides what is the same middleware
  /// (RouteEntry.entryRunningGroup), so this is what the group would run
  /// twice. Such an application chooses per route group what runs, as it
  /// had to before 1.29, and the group around every route would give
  /// cookies, a session and the CSRF check to routes it keeps without
  /// them (JSON APIs, responses a CDN caches): its routes then run what
  /// they name, and boot says so once. Runs right before the routes
  /// compile.
  void _mountWebRoutes(MiddlewareRegistry registry) {
    final pending = _webRoutes;
    if (pending == null) {
      return;
    }
    if (!registry.groups.contains('web')) {
      _webRoutes = null;
      return;
    }
    final fallbacks = Set<RouteEntry>.identity()..addAll(router.fallbackRoutes);
    final mounted = <RouteEntry>[
      ...pending.routes,
      // Only while it is still a fallback: then: may have replaced it.
      ...pending.fallbacks.where(fallbacks.contains),
    ];
    final web = Set<RouteEntry>.identity()..addAll(mounted);
    final order = router.compileOrder;
    // Every middleware factory runs here, once, in the order the routes
    // compile: a route they change is refused, and the compile keeps what
    // they made.
    final (
      named: decided,
      :route,
    ) = RouteEntry.whileDeciding<({Object? named, RouteEntry? route})>(
      router,
      order,
      () {
        ({Object? named, RouteEntry? route}) first = (named: null, route: null);
        // Web routes without methods, which never run and do not count,
        // wait for the decision: resolved once a route names the group,
        // or by the compile when the routes are mounted.
        final waiting = <RouteEntry>[];
        for (final route in order) {
          // Once one names the group, none is mounted: the others are
          // resolved as they are.
          if (!web.contains(route) || first.named != null) {
            route.resolveForCompile(registry);
            continue;
          }
          if (route.methods.isEmpty) {
            waiting.add(route);
            continue;
          }
          if (route.entryRunningGroup(registry, 'web') case final entry?) {
            first = (named: entry, route: route);
            for (final skipped in waiting) {
              skipped.resolveForCompile(registry);
            }
          }
        }
        return first;
      },
    );
    // Made: a compile that fails after it does not make it again.
    _webRoutes = null;
    if ((decided, route) case (final entry?, final route?)) {
      // A group by its whole name; an alias without its parameters.
      final named = entry is String
          ? (registry.groups.contains(entry) ? entry : _aliasName(entry))
          : entry.runtimeType.toString();
      logger.notice(
        "The web routes name the 'web' middleware group or its "
        "middleware themselves (${route.methods.first} ${route.path} "
        "names '$named'), so withRouting(web:) does not mount them in the "
        'group, as before Daravel 1.29: each runs what it names. Pass '
        'webMiddleware: const [] to keep this without this notice, or '
        "webMiddleware: const ['web'] to mount every web route in the "
        'group.',
      );
      return;
    }
    for (final route in mounted) {
      route.mountIn(const <Object>['web']);
    }
    // Web routes without methods were left for now: resolved mounted, last,
    // and under the same guard, so their factories cannot change a route
    // already resolved either.
    RouteEntry.whileDeciding(router, order, () {
      for (final route in mounted) {
        if (route.methods.isEmpty) {
          route.resolveForCompile(registry);
        }
      }
    });
  }

  static String _aliasName(String entry) {
    final separator = entry.indexOf(':');
    return separator == -1 ? entry : entry.substring(0, separator);
  }

  /// The broadcast channels `withBroadcasting(channels:)` registers, for
  /// `dartisan route:list --channels` and other tools; empty without
  /// broadcasting. Built anew on each call, from the registration
  /// function.
  ChannelRegistry get broadcastChannels {
    final registry = ChannelRegistry();
    _builder._broadcasting?.channels?.call(registry);
    return registry;
  }

  /// The Pusher protocol server and Laravel's `/broadcasting/auth`, when
  /// [ApplicationBuilder.withBroadcasting] was called and REVERB_APP_KEY
  /// and REVERB_APP_SECRET are set: on [target], the Pusher routes under
  /// [prefix], `/broadcasting/auth` unless [auth] is false.
  void _registerBroadcastingRoutes(
    Router target, {
    String prefix = '',
    bool auth = true,
  }) {
    final setup = _builder._broadcasting;
    final broadcasting = config.section<BroadcastConfig>();
    final apps = _broadcastAppProvider();
    if (setup == null || !(broadcasting.serves || apps != null)) {
      return;
    }
    // The largest message any application allows, when the provider can
    // list them (an application's own limit is checked on each message).
    final maxMessageSize = switch (apps) {
      final ListAppProvider list => list.apps.fold(
        broadcasting.maxMessageSize,
        (most, app) => app.maxMessageSize > most ? app.maxMessageSize : most,
      ),
      _ => broadcasting.maxMessageSize,
    };
    // Another provider (a table) is asked for the application before the
    // upgrade, so the connection takes messages up to its own limit. It is
    // asked that once: [PusherServer.connect] answers an unknown key, and
    // refuses the client when the lookup threw, so that it comes again. A
    // second lookup that worked would serve it with the setting's limit.
    final perApp = apps != null && apps is! ListAppProvider;

    final server = container.make<BroadcastManager>().server!;
    _broadcastPublishPrefixes.add(prefix);
    final channels = ChannelRegistry();
    setup.channels?.call(channels);
    final authorization = BroadcastAuthorization(
      broadcasting,
      channels,
      container.make<AuthManager>(),
    );
    target.match(const ['GET'], '$prefix/app/{key}', (request) async {
        if (!isWebSocketUpgrade(request)) {
          return Response.json(
            const {'message': 'Upgrade Required'},
            status: 426,
            headers: const {'upgrade': 'websocket'},
          );
        }
        final key = request.param<String>('key');
        BroadcastApp? app;
        (Object, StackTrace)? failure;
        if (perApp) {
          try {
            app = await apps.byKey(key);
          } on Object catch (error, stack) {
            failure = (error, stack);
          }
        }
        BroadcastApp? found() {
          if (failure case (final error, final stack)) {
            Error.throwWithStackTrace(error, stack);
          }
          return app;
        }

        return Response.webSocket(
          (socket, request) => server.connect(
            socket,
            request,
            key,
            lookup: perApp ? found : null,
          ),
          // As Reverb: no permessage-deflate, so no zlib state per
          // connection.
          compress: false,
          // As Reverb (Ratchet's MessageBuffer, maxMessagePayloadSize): a
          // message above the largest application's max_message_size, all
          // its fragments together, closes the connection with 1009 before
          // it is buffered. An application with a smaller limit still
          // answers pusher:error 4200 between its limit and this one.
          maxPayloadBytes: max(maxMessageSize, app?.maxMessageSize ?? 0),
          // A client too slow to read what it is sent is closed with 4100
          // ("over capacity"): Pusher clients reconnect after a backoff.
          maxBufferedBytes: broadcasting.maxBufferedBytes,
          slowClientCode: PusherServer.slowClientCode,
          // Closed at random moments of REVERB_DRAIN_SPREAD at shutdown, so
          // the clients do not all reconnect to the next server at once.
          drainSpread: broadcasting.drainSpread,
        );
      })
      ..markWebSocket()
      ..name('daravel.broadcasting.connect');
    target
      ..post(
        '$prefix/apps/{appId}/events',
        (request) => server.events(request, request.param<String>('appId')),
      )
      ..post(
        '$prefix/apps/{appId}/batch_events',
        (request) =>
            server.batchEvents(request, request.param<String>('appId')),
      )
      ..post(
        '$prefix/apps/{appId}/users/{userId}/terminate_connections',
        (request) => server.terminateConnections(
          request,
          request.param<String>('appId'),
          request.param<String>('userId'),
        ),
      )
      ..get(
        '$prefix/apps/{appId}/connections',
        (request) =>
            server.connections(request, request.param<String>('appId')),
      )
      ..get(
        '$prefix/apps/{appId}/channels',
        (request) => server.channels(request, request.param<String>('appId')),
      )
      ..get(
        '$prefix/apps/{appId}/channels/{channel}',
        (request) => server.channel(
          request,
          request.param<String>('appId'),
          request.param<String>('channel'),
        ),
      )
      ..get(
        '$prefix/apps/{appId}/channels/{channel}/users',
        (request) => server.users(
          request,
          request.param<String>('appId'),
          request.param<String>('channel'),
        ),
      );
    // Signed with the settings' secret: the application's own channels
    // (another application's are authorized by its own backend).
    if (auth && broadcasting.serves) {
      target
          .post(setup.authPath, authorization.handle)
          .name('broadcasting.auth')
          .middleware(setup.authMiddleware);
    }
  }

  /// The translator: `APP_LOCALE`, `APP_FALLBACK_LOCALE`, the lines from
  /// [ApplicationBuilder.withTranslations] and `lang/<locale>.json`.
  Translator _translator() {
    setApplicationLocale(config.section<AppConfig>().locale);
    final translator = Translator(
      fallback: env.string('APP_FALLBACK_LOCALE', 'en'),
    );
    for (final MapEntry(:key, :value) in _builder._translations.entries) {
      translator.addLines(value, key);
    }
    final lang = Directory('$basePath${Platform.pathSeparator}lang');
    if (lang.existsSync()) {
      for (final file in lang.listSync().whereType<File>()) {
        final name = file.uri.pathSegments.last;
        if (!name.endsWith('.json')) {
          continue;
        }
        final Object? json;
        try {
          json = jsonDecode(file.readAsStringSync());
        } on FormatException catch (error) {
          throw ConfigException('lang/$name is not valid JSON: $error');
        }
        if (json is! Map<String, Object?>) {
          throw ConfigException('lang/$name must be a JSON object.');
        }
        translator.addJson(json, name.substring(0, name.length - 5));
      }
    }
    return translator;
  }

  Map<String, Object?>? _openApi;

  /// The OpenAPI document of the compiled routes, built once.
  Map<String, Object?> _apiDocument() => _openApi ??= buildOpenApi(
    router.routes,
    title: '${config.section<AppConfig>().name} API',
  );

  /// Scalar options: no hosted toolbar, AI agent or MCP generator (they
  /// point to Scalar's services, not this application).
  static const String _scalarConfiguration =
      '{"showDeveloperTools":"never","agent":{"disabled":true},'
      '"mcp":{"disabled":true}}';

  /// The interactive reference (Scalar) for the document at [specUrl].
  Response _apiDocsPage(String specUrl) {
    String escape(String text) => text
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;');
    final name = escape(config.section<AppConfig>().name);
    return Response.html('''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$name API</title>
<link rel="icon" href="$daravelFaviconDataUri">
</head>
<body>
<script id="api-reference" data-url="${escape(specUrl)}" data-configuration="${escape(_scalarConfiguration)}"></script>
<script src="https://cdn.jsdelivr.net/npm/@scalar/api-reference@1.73.1"></script>
</body>
</html>
''');
  }

  Object? _health(Request request) {
    if (_draining) {
      return Response.json(const <String, Object?>{
        'status': 'draining',
      }, status: 503);
    }
    return <String, Object?>{
      'status': 'ok',
      'app': config.section<AppConfig>().name,
      'timestamp': Clock.now().toUtc().toIso8601String(),
    };
  }

  /// Readiness: runs the health checks (database, cache and any added via
  /// [ApplicationBuilder.withHealthChecks]).
  ///
  /// A child of `APP_PROCESSES` asked with its generation's token
  /// (`x-daravel-process-token`, by the supervisor) answers with it, so
  /// that a swap does not take another server on its port for it.
  Future<Object?> _ready(Request request) async {
    final token = Platform.environment['DARAVEL_PROCESS_TOKEN'];
    final headers = <String, String>{
      if (token != null &&
          token.isNotEmpty &&
          request.header('x-daravel-process-token') == token)
        'x-daravel-process-token': token,
    };
    if (_draining) {
      return Response.json(
        const <String, Object?>{'status': 'draining'},
        status: 503,
        headers: headers,
      );
    }
    if (_memoryHigh) {
      // At once, over a cached result: the checks themselves may pass.
      return Response.json(
        const <String, Object?>{
          'status': 'failing',
          'checks': {
            'memory': {'ok': false},
          },
        },
        status: 503,
        headers: headers,
      );
    }
    final result = await _readiness();
    final debug = config.section<AppConfig>().debug;
    return Response.json(
      debug ? result.body : _publicReadiness(result.body),
      status: result.healthy ? 200 : 503,
      headers: headers,
    );
  }

  /// The readiness body anyone may read: each check's name, `ok`, time and
  /// the meta its author chose to show (`HealthResult.ok({'size': 0})`).
  /// What a failing check said (a connection string, a host, a password in
  /// a URL) is in the log ([_readiness]), and in the body only with
  /// `APP_DEBUG`.
  static Map<String, Object?> _publicReadiness(Map<String, Object?> body) => {
    'status': body['status'],
    'checks': <String, Object?>{
      for (final MapEntry(:key, :value)
          in (body['checks']! as Map<String, Object?>).entries)
        if (value case final Map<String, Object?> check)
          key: <String, Object?>{
            for (final MapEntry(:key, :value) in check.entries)
              if (key != 'error') key: value,
          },
    },
  };

  /// How long a readiness result answers further probes.
  static const Duration readinessCacheTtl = Duration(seconds: 1);

  Future<({bool healthy, Map<String, Object?> body})>? _readinessRun;
  ({bool healthy, Map<String, Object?> body})? _readinessResult;
  final Stopwatch _readinessAge = Stopwatch();

  /// The checks run once at a time per worker, and their result answers
  /// the probes of the next [readinessCacheTtl]: every probe used to run
  /// `SELECT 1` and a cache write, read and delete, in parallel, so a
  /// slow database pinned a pool connection per probe (#165).
  Future<({bool healthy, Map<String, Object?> body})> _readiness() {
    final cached = _readinessResult;
    if (cached != null && _readinessAge.elapsed < readinessCacheTtl) {
      return Future.value(cached);
    }
    return _readinessRun ??= healthChecker
        .run()
        .then((result) {
          _readinessResult = result;
          _readinessAge
            ..reset()
            ..start();
          // At most once per readinessCacheTtl per worker.
          final checks = result.body['checks']! as Map<String, Object?>;
          for (final MapEntry(:key, :value) in checks.entries) {
            final check = value! as Map<String, Object?>;
            if (check['ok'] != true) {
              logger.warning('Readiness check [$key] failed', <String, Object?>{
                // A check's error often quotes its DSN or URL.
                'error': switch (check['error']) {
                  final String text => redactUrlInText(text),
                  final other => other,
                },
              });
            }
          }
          return result;
        })
        .whenComplete(() => _readinessRun = null);
  }

  /// The configured readiness checks, one checker for the application's
  /// life: it remembers a check that timed out and still runs, and does
  /// not start it again until it ends (#165).
  HealthChecker get healthChecker => _healthChecker;

  late final HealthChecker _healthChecker = HealthChecker(<HealthCheck>[
    if (_builder._defaultHealthChecks) ...[
      DatabaseHealthCheck(() => container.make<DatabaseManager>()),
      // By its store: Redis gone is not a reason to take out every server.
      CacheHealthCheck(() => container.make<CacheManager>(), critical: null),
    ],
    ..._builder._healthChecks,
  ], coordinator: container.make<CoordinatorChannel>());

  /// Starts the measurements of `dartisan doctor --live` (event loop lag,
  /// and publishing this isolate's report) when `DOCTOR_LIVE_TOKEN` is set;
  /// the server calls it once it listens.
  @internal
  void startLiveDoctor() => _liveDoctor?.start();

  /// `GET /_daravel/doctor` (`dartisan doctor --live`, #448): the state of
  /// this server process for a request from this machine with the token
  /// ([liveDoctorAccess]); 401 for one from this machine without it.
  /// Anything else goes on to [next], as for a path nothing serves.
  Future<Response> _liveDoctorGate(Request request, Next next) async {
    if (request.path != LiveDoctorConfig.path) {
      return next(request);
    }
    switch (liveDoctorAccess(
      request,
      config.section<LiveDoctorConfig>().token!,
    )) {
      case LiveDoctorAccess.hidden:
        return next(request);
      case LiveDoctorAccess.unauthenticated:
        return Response.json(const <String, Object?>{
          'message': 'Unauthenticated.',
        }, status: 401);
      case LiveDoctorAccess.granted:
        return request.method == 'GET' || request.method == 'HEAD'
            ? _liveDiagnosis(request)
            : next(request);
    }
  }

  /// The maximum of `?queues=` names sized.
  static const int _liveQueueLimit = 20;

  Future<Response> _liveDiagnosis(Request request) async {
    final doctor = _liveDoctor!;
    const limit = Duration(seconds: 5);
    // Awaited here rather than through catchError: the work's own type
    // may not admit what [failed] gives (`render()` is a Future<String>,
    // its failure null), and catchError would throw on that.
    Future<T> bounded<T>(
      Future<T> work,
      T Function(Object error) failed,
    ) async {
      try {
        return await work.timeout(limit);
      } on Object catch (error) {
        return failed(error);
      }
    }

    String failure(Object error) =>
        error is TimeoutException ? 'timed out' : diagnosisLine(error);
    final queueNames = (request.uri.queryParameters['queues'] ?? '')
        .split(',')
        .map((name) => name.trim())
        .where((name) => name.isNotEmpty)
        .take(_liveQueueLimit)
        .toSet();
    final (workers, readiness, database, queues, metricsText) = await (
      bounded<LiveReports>(
        doctor.reports(),
        (error) => (workers: <String, Object?>{}, collected: false),
      ),
      bounded<Map<String, Object?>>(
        _readiness().then((result) => _redactedReadiness(result.body)),
        (error) => <String, Object?>{'error': failure(error)},
      ),
      bounded(
        _livePool(),
        (error) => <String, Object?>{'error': failure(error)},
      ),
      bounded(
        _liveQueues(queueNames),
        (error) => <String, Object?>{'error': failure(error)},
      ),
      bounded<String?>(container.make<AppMetrics>().render(), (error) => null),
    ).wait;
    final appConfig = config.section<AppConfig>();
    final configured = env.maybeString('APP_ISOLATES');
    // The HTTP isolates of this process, each of which reports: a number,
    // or what `auto` chose (handed to the isolates as a number).
    final expected = int.tryParse(configured ?? '1') ?? _serverSizing?.isolates;
    final remote = container.make<CoordinatorChannel>();
    final metricsEnabled = config.section<MetricsConfig>().enabled;
    return Response.json(
      <String, Object?>{
        'doctor': 1,
        'answered_by': doctor.name,
        'environment': appConfig.env,
        'draining': _draining,
        'process': <String, Object?>{
          'pid': pid,
          'rss_bytes': ProcessInfo.currentRss,
          'max_rss_bytes': ProcessInfo.maxRss,
          'memory_limit_bytes': ?memoryLimit,
          'processors': usableProcessors,
        },
        'isolates': <String, Object?>{
          'configured': configured ?? '1',
          'expected': ?expected,
          // False when the coordinator did not answer: only the isolate
          // that answers is in workers.
          'collected': workers.collected,
          'workers': workers.workers,
        },
        'readiness': readiness,
        'database': database,
        'queues': queues,
        'metrics_enabled': metricsEnabled,
        // `process` when the numbers are every isolate's; `worker` when
        // they are only the answering isolate's: with METRICS_ENABLED
        // off the other isolates never publish theirs.
        'metrics_scope': metricsEnabled || !remote.isRemote
            ? 'process'
            : 'worker',
        'metrics': metricsText,
      },
      headers: const <String, String>{'cache-control': 'no-store'},
    );
  }

  /// [body] of the readiness checks with each error as [diagnosisLine]
  /// gives it: its first line, the address or DSN it quotes redacted.
  static Map<String, Object?> _redactedReadiness(
    Map<String, Object?> body,
  ) => <String, Object?>{
    ...body,
    'checks': <String, Object?>{
      for (final MapEntry(:key, :value)
          in ((body['checks'] as Map<String, Object?>?) ?? const {}).entries)
        key: switch (value) {
          {'error': final String error} => <String, Object?>{
            ...value as Map<String, Object?>,
            'error': diagnosisLine(error),
          },
          _ => value,
        },
    },
  };

  /// The default database connection: its pool, the time a `SELECT 1`
  /// waited for a pooled connection and the time it took.
  Future<Map<String, Object?>> _livePool() async {
    final db = config.section<DatabaseConfig>();
    final name = db.defaultConnection;
    final connection = db.connections[name];
    final probe = PoolWaitProbe();
    final clock = Stopwatch()..start();
    Object? error;
    try {
      await probe.run(
        () => container.make<DatabaseManager>().select(
          'SELECT 1',
          const <Object?>[],
          name,
        ),
      );
    } on Object catch (caught) {
      error = caught;
    }
    clock.stop();
    int? pool;
    try {
      pool = DatabaseConfig.poolSizeOption(
        connection?.options['pool'],
        connection: name,
      );
    } on ConfigException {
      pool = null;
    }
    return <String, Object?>{
      'connection': name,
      'driver': ?connection?.driver,
      'pool_size': ?pool,
      'select_ms': clock.elapsedMicroseconds / 1000,
      if (probe.measured) 'pool_wait_ms': probe.waited.inMicroseconds / 1000,
      if (error != null) 'error': diagnosisLine(error),
    };
  }

  /// The size of the default queue and of [names] on the default queue
  /// connection.
  Future<Map<String, Object?>> _liveQueues(Set<String> names) async {
    final queue = config.section<QueueConfig>();
    final driver = container.make<QueueManager>().connection();
    final sizes = <String, Object?>{};
    for (final name in {queue.defaultQueue, ...names}) {
      try {
        sizes[name] = await driver.size(name);
      } on Object catch (error) {
        sizes[name] = <String, Object?>{'error': diagnosisLine(error)};
      }
    }
    return <String, Object?>{
      'connection': queue.defaultConnection,
      'sizes': sizes,
    };
  }

  Future<Object?> _metrics(Request request) async {
    final token = config.section<MetricsConfig>().token;
    if (token != null) {
      final header = request.headers['authorization'] ?? '';
      if (!constantTimeEquals(header, 'Bearer $token')) {
        return Response.json(const <String, Object?>{
          'message': 'Unauthenticated.',
        }, status: 401);
      }
    }
    final text = await container.make<AppMetrics>().render();
    return Response(
      headers: Headers(<String, Object>{
        'content-type': 'text/plain; version=0.0.4; charset=utf-8',
      }),
      body: BytesBody(utf8.encode(text)),
    );
  }

  /// Handles one request inside a fresh request scope (used by the server
  /// engine and the test client).
  /// [prepare] runs inside the request scope before the kernel (the test
  /// client uses it for `actingAs`), and [answered] with the response once
  /// the kernel has given it, before the scope ends: the test client reads
  /// the body there and then runs what the server engine runs after a
  /// response (`kernel.terminate`), which this method leaves to its caller.
  /// The body of a response given to [answered] is its to read, and the
  /// scope has ended when the call returns.
  ///
  /// A response with a streamed body keeps the request's scope, and what
  /// the scope holds (its uploaded files, whatever its `onDispose`
  /// callbacks release), until the body has ended or the caller cancelled
  /// its subscription: read it (`bodyBytes()`, which cancels when the body
  /// fails) or listen to it and cancel. An error of the body alone does
  /// not end the scope for a reader that goes on listening. The scope of a
  /// response whose body is never listened to is not disposed.
  Future<Response> handle(
    Request request, {
    FutureOr<void> Function()? prepare,
    FutureOr<void> Function(Response response)? answered,
  }) async {
    // Not awaited again by every request: a boot happens once.
    if (!_booted) {
      await boot();
    }
    Future<void>? streaming;
    return container.runScoped<Response>('request', (scope) async {
      scope.put<Request>(request);
      scope.onDispose(request.releaseRefusedBody);
      await prepare?.call();
      final response = await kernel.handle(request);
      if (answered != null) {
        await answered(response);
        return response;
      }
      if (response.body case StreamBody(:final stream, :final contentLength)) {
        // The server engine writes a streamed body inside the request's
        // scope; so does this path: the scope ends once the body is read
        // to its end, fails, or its reader cancels (a server-sent event
        // stream that uses Auth or Gate after the handler returned).
        final done = Completer<void>();
        streaming = done.future;
        return response.withBody(
          StreamBody(_untilRead(stream, done), contentLength: contentLength),
        );
      }
      return response;
    }, holdOpen: (_) => streaming);
  }

  /// [source], completing [done] when it ends, fails or is cancelled.
  /// [source] is listened to in the zone of this call (the request's), as
  /// the server engine writes it there: an `async*` body runs where it is
  /// listened to, so `Request.current` and the scope's services resolve.
  static Stream<List<int>> _untilRead(
    Stream<List<int>> source,
    Completer<void> done,
  ) {
    void finish() {
      if (!done.isCompleted) {
        done.complete();
      }
    }

    final zone = Zone.current;
    late final StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    controller = StreamController<List<int>>(
      onListen: () {
        try {
          subscription = zone.run(
            () => source.listen(
              controller.add,
              onError: controller.addError,
              onDone: () {
                finish();
                unawaited(controller.close());
              },
            ),
          );
        } on Object catch (error, stackTrace) {
          // A source that refuses its listener (one read already): the
          // reader gets that as the body's error, where the server engine's
          // write would fail, and the scope ends.
          controller.addError(error, stackTrace);
          finish();
          unawaited(controller.close());
        }
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      // The reader went away: the scope ends now, as it would after the
      // server engine's write failed. The source's cancel may wait for its
      // generator's next `yield`, which an idle stream never reaches, and
      // the scope must not wait for it (its database connection and
      // what else it holds would stay taken).
      //
      // The source is cancelled in the request's zone: what it throws
      // while it is cancelled (the `finally` of an `async*` body, which
      // then runs after the scope ended) is reported as an uncaught error
      // of the request's scope and does not reach the zone of the reader.
      // (Over a socket, when the client disconnects, the cancel comes from
      // the socket's error handling and such an error is one of the
      // server's zone.)
      onCancel: () {
        finish();
        zone.run(() {
          final cancelled = subscription?.cancel();
          if (cancelled != null) {
            unawaited(cancelled);
          }
        });
      },
    );
    return controller.stream;
  }

  /// Runs [body] inside a scope named [scope] with this application's
  /// container active (commands, tests, scripts).
  Future<R> run<R>(
    FutureOr<R> Function() body, {
    String scope = 'command',
  }) async {
    await boot();
    return container.runScoped<R>(scope, (_) => body());
  }

  /// Makes every registered singleton that is not made yet, as a request
  /// that needs it would, and answers those that failed with their error:
  /// before the first request, a [ScopeRequiredException] for each that
  /// takes a `scoped` service, `Request.current`, `Auth.user` or
  /// `Session.current`.
  ///
  /// `dartisan doctor` calls it. In a test of the application:
  ///
  /// ```dart
  /// expect(
  ///   (await app.buildSingletons()).values.whereType<ScopeRequiredException>(),
  ///   isEmpty,
  /// );
  /// ```
  ///
  /// What was made stays, and a factory that connects or starts something
  /// does so here. One that is a `Future` has five seconds to fail. A
  /// singleton with `keepsScoped` is not made. What a factory reads after an
  /// `await` is only found when that throws: a `scoped` service does,
  /// `Request.current` is null there. No middleware ran for the request here:
  /// what one puts into the scope (`Session` asked for by its type, say) is a
  /// [BindingResolutionException], and a factory that takes a session, a user,
  /// a locale or a [Context] value only when there is one is not found.
  Future<Map<BindingKey, Object>> buildSingletons() async {
    await boot();
    return container.runScoped(
      'request',
      (scope) {
        scope.put<Request>(Request.fake(path: '/'));
        return container.buildSingletons();
      },
      onUncaughtError: (error, stackTrace) => logger.error(
        'What a singleton started has failed',
        error: error,
        stackTrace: stackTrace,
      ),
    );
  }

  /// Serves with [factory]: in-process when `isolates <= 1`, otherwise a
  /// [Supervisor] spawns `isolates` workers that each build their own
  /// application. Returns the process exit code.
  ///
  /// With [embedQueue] / [embedScheduler] (or `SERVER_EMBED_QUEUE` /
  /// `SERVER_EMBED_SCHEDULER`), a queue worker and the scheduler run in their
  /// own isolates in the same process and stop with the server.
  /// [commandRunner] lets the embedded scheduler run console commands (the
  /// CLI passes its own); without it, scheduled commands fail and are logged.
  /// [embedWorkers] (`serve --embed-worker`, `SERVER_EMBED_WORKERS`) names
  /// isolates registered with [ApplicationBuilder.withEmbeddedWorker]; a
  /// name nothing registered is a [ConfigException].
  ///
  /// With [processes] (or `APP_PROCESSES`) above 1, a [ProcessSupervisor]
  /// runs that many copies of this program with [childArguments]; each
  /// child serves on the host and the port of its own that the supervisor
  /// gives it, whatever [host] and [port] it passes here. With
  /// `SERVER_SWAP=true` and without [processes], it runs a single one too, so
  /// that a server of one process can [ProcessSupervisor.swap].
  ///
  /// [maxConcurrency] (`serve --max-concurrency`, `HTTP_MAX_CONCURRENCY`) is
  /// [ServeOptions.maxConcurrency]; a negative number is an [ArgumentError],
  /// thrown before [factory] is called. [concurrency] is the same limit with
  /// the choice to let each worker set it ([HandlerConcurrency.auto]); both
  /// at once are an [ArgumentError] too, and so are bounds that cannot hold.
  ///
  /// [arguments] are those of the program (`main(List<String> args)` of
  /// `bin/server.dart`). There is one, `serve:swap`: it serves nothing, asks
  /// the server that runs for a [ProcessSupervisor.swap] and waits. The exit
  /// code is 0 when the new release serves, 1 when the one before serves on
  /// (the line printed says why), and 2 when no server runs here or the
  /// outcome does not come in time (`--timeout=<seconds>`; `--port=<number>`
  /// where several run). With any other, nothing is served, a message says
  /// where the settings come from, and the exit code is 64.
  /// Those of a child of [processes] are [childArguments], and are let
  /// through.
  ///
  /// Given [arguments], also an empty list, it speaks for the program: a
  /// start that fails (the port is taken, a setting is wrong, a provider does
  /// not reach its database) is one line on stderr and the exit code 1, as
  /// `dartisan serve` has it ([commandFailureReport]; `DARAVEL_DEBUG=true`
  /// adds the stack trace). Without them the error is thrown, as is one that
  /// is not reported that way. A program that sets its `exitCode` to that 1
  /// and is still running a second later, by what the failed start left, is
  /// ended, unless it has called this again.
  ///
  /// Before it serves, it checks that `CACHE_STORE`, `CACHE_LIMITER` and
  /// `QUEUE_UNIQUE_LOCK_STORE` are shared where several instances serve:
  /// with [processes] above 1, a `memory` or `process` store is a
  /// [ConfigException]; with `APP_CLUSTERED=true` (replicas behind a load
  /// balancer, whatever [processes] is), so is a `memory`, `array`,
  /// `process` or `file` store. With `APP_CLUSTERED` unset, a production
  /// server with one of those logs one warning instead.
  /// `APP_CLUSTERED=false` turns off that warning (not the check of
  /// [processes]), and `APP_PROCESSES_ALLOW_UNSHARED_STATE=true` turns off
  /// all of these checks. The checks run once, in the process that calls
  /// this (the parent of [processes], not its children); [serve] on its
  /// own does not check.
  ///
  /// Returns the exit code for `exitCode`: 0 after a stop, 1 after a crash
  /// loop or a stop in which a worker crashed, and [MemoryThresholds.exitCode] when the server stopped near its
  /// memory limit (`SERVER_MEMORY_RESTART_PERCENT`) to be started again. With
  /// `SHUTDOWN_REPORT_FORCED=true` a stop that cut requests or jobs off at the
  /// end of `SHUTDOWN_TIMEOUT` is [ServeOptions.forcedStopExitCode], not 0.
  static Future<int> serveWith(
    ApplicationFactory factory, {
    String? host,
    int? port,
    int? isolates,
    bool? embedQueue,
    bool? embedScheduler,
    List<String>? embedWorkers,
    int? maxInFlight,
    Duration? maxQueueDelay,
    int? maxConcurrency,
    HandlerConcurrency? concurrency,
    ScheduleCommandRunner? commandRunner,
    int? processes,
    List<String> childArguments = const <String>[],
    List<String>? arguments,
  }) async {
    if (arguments != null &&
        arguments.isNotEmpty &&
        !Platform.environment.containsKey('DARAVEL_PROCESS_INDEX')) {
      if (arguments.first == swapCommand) {
        // Not booted: the server that runs has all it needs.
        return runSwapCommand(factory().basePath, arguments.sublist(1));
      }
      // Without what follows a `=`, which may be a secret.
      final given = arguments.map((a) => a.split('=').first).join(' ');
      _writeToStderr(
        'The server takes no arguments, but was given: $given. Its settings '
        'come from the environment and .env (APP_HOST, APP_PORT, '
        'APP_ISOLATES, APP_PROCESSES, SERVER_EMBED_QUEUE, ...); the flags '
        'are those of `dartisan serve`. Only `$swapCommand` serves nothing '
        'and is taken: it swaps the server that runs to a new release.',
      );
      return 64;
    }
    if ((arguments == null || arguments.isEmpty) && swapArgumentLost()) {
      _writeToStderr(
        '`$swapCommand` was not started: bin/server.dart keeps its arguments '
        'to itself, so this would be a second server. Hand them on: '
        '`Application.serveWith(createApp, arguments: arguments)`, with '
        '`main(List<String> arguments)`.',
      );
      return 64;
    }
    if (arguments != null) {
      try {
        return await serveWith(
          factory,
          host: host,
          port: port,
          isolates: isolates,
          embedQueue: embedQueue,
          embedScheduler: embedScheduler,
          embedWorkers: embedWorkers,
          maxInFlight: maxInFlight,
          maxQueueDelay: maxQueueDelay,
          maxConcurrency: maxConcurrency,
          concurrency: concurrency,
          commandRunner: commandRunner,
          processes: processes,
          childArguments: childArguments,
        );
      } on Object catch (error, stackTrace) {
        final report = commandFailureReport(error, stackTrace, const []);
        if (report == null) {
          rethrow;
        }
        _writeToStderr(report);
        // Thrown, the error would end the process, whatever the boot left
        // running. Not where a program runs this in an isolate of its own,
        // nor where it does not end with what this returns.
        if (Isolate.current.debugName == 'main') {
          await ExitBackstop.arm(
            const Duration(seconds: 1),
            1,
            () async {},
            ifFailed: true,
          );
        }
        return 1;
      }
    }
    // Before anything starts: the processes of APP_PROCESSES are handed the
    // argument as HTTP_MAX_CONCURRENCY, and each would refuse it only after
    // its boot, at every restart.
    if (maxConcurrency != null && maxConcurrency < 0) {
      throw ArgumentError.value(
        maxConcurrency,
        'maxConcurrency',
        'must be a positive integer, or 0 for no limit',
      );
    }
    if (maxConcurrency != null && concurrency != null) {
      throw ArgumentError.value(
        concurrency,
        'concurrency',
        'cannot be given together with maxConcurrency',
      );
    }
    concurrency?.checkBounds('concurrency');
    // A server before this one may have ended, or failed to start.
    ExitBackstop.disarm();
    final guard = ServeGuard();
    final probe = guard.create(factory);
    // Command-line flags: the config checks at boot see the embedded
    // workers too, not only the environment's, and the default of
    // HASH_CONCURRENCY counts the isolates the server runs (the Supervisor
    // does the same for its workers, as APP_PROCESSES does for its
    // processes).
    final flags = {
      if (isolates != null) 'APP_ISOLATES': '$isolates',
      // APP_ISOLATES=auto shares the processors between them.
      if (processes != null) 'APP_PROCESSES': '$processes',
      if (embedQueue != null) 'SERVER_EMBED_QUEUE': '$embedQueue',
      if (embedScheduler != null) 'SERVER_EMBED_SCHEDULER': '$embedScheduler',
      // An empty list (`reverb:start`) runs none, whatever the environment
      // names.
      if (embedWorkers != null) 'SERVER_EMBED_WORKERS': embedWorkers.join(','),
    };
    if (flags.isNotEmpty) {
      probe.overrideEnv(flags);
    }
    probe.sizeForServing();
    // Before the boot, which may take a while: what had booted is released
    // when the process is asked to stop meanwhile (#1037).
    final starting = probe._startStop()
      ..watchSignals()
      ..watchParent(Platform.environment);
    // Closed once, whichever way it ends; then the process of a server that
    // was told to stop has a limit, as one that served.
    Future<void> ended() async {
      await starting.close();
      if (starting.asked) {
        probe._limitExit(ServeOptions(shutdownTimeout: starting.left), 0);
      }
    }

    try {
      // Releases what it started when it fails.
      await probe._bootGuarded(guard);
    } on _StoppedBeforeBooted {
      try {
        // A failure of the release is thrown, as after serving.
        await probe.shutdown();
      } finally {
        await ended();
      }
      return 0;
    } on Object {
      await ended();
      rethrow;
    }
    try {
      return await _serveBooted(
        factory,
        probe,
        starting,
        host: host,
        port: port,
        isolates: isolates,
        embedQueue: embedQueue,
        embedScheduler: embedScheduler,
        embedWorkers: embedWorkers,
        maxInFlight: maxInFlight,
        maxQueueDelay: maxQueueDelay,
        maxConcurrency: maxConcurrency,
        concurrency: concurrency,
        commandRunner: commandRunner,
        processes: processes,
        childArguments: childArguments,
      );
    } on Object {
      // Refused before it served (a setting, a store that is not shared):
      // what the boot opened is closed. The refusal is what is thrown.
      await probe._releaseFailedStart();
      rethrow;
    } finally {
      await ended();
    }
  }

  /// [serveWith] once [probe], the application of the main isolate, has
  /// booted; [starting] hears a stop until something serves.
  static Future<int> _serveBooted(
    ApplicationFactory factory,
    Application probe,
    StartStop starting, {
    required String? host,
    required int? port,
    required int? isolates,
    required bool? embedQueue,
    required bool? embedScheduler,
    required List<String>? embedWorkers,
    required int? maxInFlight,
    required Duration? maxQueueDelay,
    required int? maxConcurrency,
    required HandlerConcurrency? concurrency,
    required ScheduleCommandRunner? commandRunner,
    required int? processes,
    required List<String> childArguments,
  }) async {
    if (starting.asked) {
      // The stop came in the last step of the boot.
      await probe.shutdown();
      return 0;
    }
    probe.giveBackMemory();
    // APP_ISOLATES=auto chose several isolates, and the booted application
    // shows a store or queue of one isolate the environment did not (one
    // of withCacheStore or a provider): one isolate, without a second boot
    // (its providers would run twice). What was sized at boot stays, and
    // the line says so.
    if (probe.holdForIsolateState().isNotEmpty) {
      isolates = 1;
    }
    probe.ensureAppKey();
    // The numbers APP_ISOLATES=auto and DB_POOL_SIZE=auto stand for: every
    // isolate and process of the server is handed them, rather than
    // sizing them again (a worker would not know that its parent's pool
    // was sized).
    // A child of APP_PROCESSES runs what its parent handed it, over its
    // own arguments: its pool was sized for them.
    if (probe._handed.containsKey('APP_ISOLATES')) {
      isolates = null;
      embedQueue = null;
      embedScheduler = null;
      embedWorkers = null;
    }
    final sized = probe.serverSizing;
    // And a pool, sized or set, as one number: every isolate and process
    // runs with the pool of this one, as with a number set for all.
    final pool = int.tryParse(probe.env.maybeString('DB_POOL_SIZE') ?? '');
    final handed = <String, String>{
      ...?sized?.environment,
      if (pool != null && pool >= 1) 'DB_POOL_SIZE': '$pool',
    };
    if (probe.describeServerSizing() case final line?) {
      probe.logger.info(line);
    }
    // ADR-027: several processes on consecutive ports behind a proxy. A
    // child (DARAVEL_PROCESS_INDEX set) serves normally, whatever
    // [processes] says.
    final processCount = processes ?? probe.env.integer('APP_PROCESSES', 1);
    final child = probe.env.has('DARAVEL_PROCESS_INDEX');
    // SERVER_SWAP=true: one process that can swap needs the supervisor too.
    // Not where the code or the command line says how many there are: what
    // passes 1 (`reverb:start`) has no arguments for a child.
    final swaps = processes == null && probe.env.boolean('SERVER_SWAP');
    if ((processCount > 1 || swaps) && !child) {
      final options = ServeOptions.fromEnv(
        probe.env,
        host: host,
        port: port,
        // Held to 1 after boot: the environment keeps the number it booted
        // with.
        isolates: isolates,
        // As the children get them: an option wins over the environment
        // here too, also over a value there that cannot be read.
        maxConcurrency: maxConcurrency,
        concurrency: concurrency,
      );
      // What this process sized and runs, also for a child started again
      // after .env changed: its pool was sized for these isolates.
      final children = <String, String>{
        ...handed,
        // 1 or less serves in the process.
        'APP_ISOLATES': '${options.isolates < 1 ? 1 : options.isolates}',
        'SERVER_EMBED_QUEUE': '${options.embedQueue}',
        'SERVER_EMBED_SCHEDULER': '${options.embedScheduler}',
        'SERVER_EMBED_WORKERS': options.embedWorkers.join(','),
        EmbeddedQueueWorkers.variable: options.embedQueueWorkers.join(';'),
        if (maxInFlight != null) 'HTTP_MAX_IN_FLIGHT': '$maxInFlight',
        if (maxQueueDelay != null)
          'HTTP_MAX_QUEUE_DELAY': '${maxQueueDelay.inMilliseconds}ms',
        if (maxConcurrency != null) 'HTTP_MAX_CONCURRENCY': '$maxConcurrency',
        if (concurrency != null) 'HTTP_MAX_CONCURRENCY': '$concurrency',
      };
      if (processCount > 1) {
        probe._ensureProcessesShareState(processCount);
      }
      probe
        // Replicas of this supervisor, too: the file store, which its
        // processes share, is not shared with them.
        .._ensureClusterSharesState()
        // What each child would refuse when it starts (a queue or its locks
        // of one isolate, with the isolates and embedded worker handed to
        // it, or a worker that nothing registered), refused here once, rather
        // than children that exit and are started again until the supervisor
        // gives up.
        .._ensureServeable(options)
        .._ensureEmbeddedWorkers(options.embedWorkers)
        .._warnOfLocalDisks();
      // Said once, here, rather than by every child.
      for (final kept in probe.processLocalState(processCount)) {
        probe.logger.warning(kept.advice);
      }
      final logger = probe.logger;
      final health = probe.healthPath;
      await probe.shutdown();
      // The server before this one may have it still, and so may one that goes
      // on, and a disk may be away: the supervisor sees to that.
      Future<SwapReport?> open(Duration wait) => SwapReport.open(
        probe.basePath,
        port: options.port,
        // The new processes get ready, then the old ones drain.
        limit:
            options.readyTimeout +
            options.shutdownTimeout +
            const Duration(seconds: 2),
        logger: logger,
        wait: wait,
        onHeld: () {},
        throws: true,
      );
      SwapReport? report;
      try {
        report = await open(const Duration(seconds: 2));
      } on FileSystemException {
        // Warned of when the next look fails too.
      }
      if (starting.asked) {
        await report?.close();
        return 0;
      }
      // A swap (SIGHUP) starts what is at the path this process was
      // started from now: a symlink moved to a new release starts that
      // release. Found on the PATH instead, the same executable again.
      final nextExecutable = ProcessSupervisor.launcherPath(
        launchedAs: Platform.executable,
        resolved: Platform.resolvedExecutable,
        logger: logger,
      );
      final supervisor = ProcessSupervisor(
        executable: Platform.resolvedExecutable,
        arguments: selfArguments(childArguments),
        options: options,
        processes: processCount < 1 ? 1 : processCount,
        logger: logger,
        readinessPath: health == null
            ? null
            : '${health == '/' ? '' : health}/ready',
        nextExecutable: () => nextExecutable,
        environment: <String, String>{
          ...children,
          // Read by the child over its withEnv, which wins over the
          // environment given here; checked here as the child reads it.
          'DARAVEL_PROCESS_OVERRIDES': probe._handedToChildren(children),
        },
      )..report = report;
      supervisor
        ..holder = (() => runningServer(probe.basePath, options.port))
        ..servers = () => runningServers(probe.basePath);
      if (report == null) {
        // Not waited for: it is asked for again.
        supervisor.takeReport = () => open(Duration.zero);
      }
      // It watches the signals from the moment it runs.
      final running = supervisor.run();
      starting.handOver();
      var code = 0;
      try {
        code = await running;
      } on Object {
        if (!supervisor.stoppedWhileStarting) {
          rethrow;
        }
      } finally {
        await supervisor.report?.close();
      }
      if (supervisor.stoppedBySignal) {
        probe._limitExit(options, code);
      }
      return code;
    }
    if (child) {
      // The parent checked the `.env` of the release it was started from; a
      // swap may have started this child from another one.
      final siblings = probe.env.integer('DARAVEL_PROCESS_COUNT', 1);
      if (siblings > 1) {
        probe._ensureProcessesShareState(siblings);
      }
      // The parent has said the warnings, once for all its children.
      if (probe.env.has('DARAVEL_PROCESS_COUNT')) {
        probe._ensureClusterSharesState(warns: false);
      }
    } else {
      // A child of APP_PROCESSES leaves it to its parent, which checked.
      probe
        .._ensureClusterSharesState()
        .._warnOfLocalDisks();
    }
    final options = ServeOptions.fromEnv(
      probe.env,
      // A child serves where its supervisor put it (APP_HOST, and a port
      // of its own in APP_PORT), not on the host and port of the arguments
      // it shares with the supervisor and the other children.
      host: child ? null : host,
      port: child ? null : port,
      isolates: isolates,
      embedQueue: embedQueue,
      embedScheduler: embedScheduler,
      embedWorkers: embedWorkers,
      maxInFlight: maxInFlight,
      maxQueueDelay: maxQueueDelay,
      maxConcurrency: maxConcurrency,
      concurrency: concurrency,
    );
    probe._ensureServeable(options);
    probe._ensureEmbeddedWorkers(options.embedWorkers);
    // Once, here in the main isolate, rather than in every worker.
    if (probe.config.section<DatabaseConfig>().sharesSqliteFile(
      options.isolates,
    )) {
      probe.logger.warning(
        'SQLite with ${options.isolates} isolates: SQLite calls are '
        'synchronous, so a worker waiting for another isolate\'s write lock '
        '(busy_timeout, up to 5 s) blocks its whole event loop. Use '
        'PostgreSQL for production with APP_ISOLATES > 1 (Deployment guide, '
        '"Concurrency").',
      );
    }
    for (final kept in probe.isolateLocalState(options.isolates)) {
      probe.logger.warning(kept.advice);
    }
    // What auto chose is said in its line, with why.
    final sizing = sized?.isolates != null
        ? null
        : isolateSizingAdvice(
            production: probe.config.section<AppConfig>().isProduction,
            isolates: options.isolates,
          );
    if (sizing != null) {
      probe.logger.notice(sizing);
    }
    // The isolates of this process are one group, and the VM runs a fixed
    // number of them at a time.
    final budget = probe.config.section<AppConfig>().isProduction
        ? isolateBudgetAdvice(
            isolates: options.isolates,
            hashing: probe.config.section<HashConfig>().effectiveConcurrency,
            concurrency: Concurrency.maxWorkers,
            embedded: options.embeddedIsolates,
          )
        : null;
    if (budget != null) {
      probe.logger.warning(budget);
    }
    final roles = [
      if (options.embedQueue) EmbeddedRole.queue,
      if (options.embedScheduler) EmbeddedRole.scheduler,
    ];
    if (options.embedQueueWorkers.isNotEmpty && !options.embedQueue) {
      probe.logger.warning(
        '${EmbeddedQueueWorkers.variable} is set, but the embedded queue '
        'worker is off: set SERVER_EMBED_QUEUE=true or serve --embed-queue '
        'to run its workers.',
      );
    }
    // One coordinator for the whole process: the server's isolates and the
    // embedded workers share its process cache, rate limits and locks.
    final Coordinator? coordinator;
    if (options.isolates <= 1) {
      final channel = probe.container.make<CoordinatorChannel>();
      coordinator = channel is LocalCoordinatorChannel
          ? channel.coordinator
          : null;
    } else {
      final cacheConfig = probe.config.section<CacheConfig>();
      coordinator = probe._registerCoordinatorServices(
        createStandardCoordinator(
          processCacheMaxEntries: cacheConfig.processMaxEntries,
          jwtDenylistMaxEntries: cacheConfig.jwtDenylistMaxEntries,
          onWarning: probe.logger.warning,
          // Blueprint #141 K1: when bulk calls wait, then are refused.
          lagWarn: Duration(
            milliseconds: probe.env.integer('COORDINATOR_LAG_WARN_MS', 5),
          ),
          lagShed: Duration(
            milliseconds: probe.env.integer('COORDINATOR_LAG_SHED_MS', 50),
          ),
        ),
      );
    }
    // The embedded workers stop when the server starts draining (a stop
    // signal, a stop the application asks for, the parent of an
    // APP_PROCESSES child going away, a supervisor's crash loop), in the
    // same SHUTDOWN_TIMEOUT as the requests in flight, so a process
    // manager's grace period above the timeout is enough. Once asked, the
    // same stop is awaited again when serving has ended.
    EmbeddedWorkers? embedded;
    Future<void>? embeddedStopped;
    // Never fails: it is awaited again from other zones, where a failure
    // would not arrive. A failure is logged where the stop runs.
    Future<void> stopEmbedded() => embeddedStopped ??=
        (embedded?.stop(timeout: options.shutdownTimeout) ?? Future.value())
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) =>
                  probe.logger.error(
                    'Stopping the embedded workers failed',
                    error: error,
                    stackTrace: stackTrace,
                  ),
            );
    // Since the server was told to stop: the launcher of a child counts too.
    final sinceStop = Stopwatch();
    void onServerStopping() {
      sinceStop.start();
      if (embedded != null) {
        unawaited(stopEmbedded());
      }
    }

    void limitExit(int code) => probe._limitExit(
      options,
      code,
      stopping: child ? sinceStop.elapsed : null,
    );
    Supervisor? supervisor;
    // Whether the requests of this isolate's own server were cut off.
    var forced = false;
    // The code of a server that ended with [code], once the embedded workers
    // have stopped too: SHUTDOWN_REPORT_FORCED=true tells of what was cut.
    Future<int> codeOf(int code) async {
      if (code != 0 || !options.reportForcedStop) {
        return code;
      }
      await stopEmbedded();
      return forced ||
              (supervisor?.wasForced ?? false) ||
              (embedded?.wasForced ?? false)
          ? ServeOptions.forcedStopExitCode
          : code;
    }

    // Ends the database sessions of a worker that is killed or dies (#207):
    // a manager of this isolate's own, opened when first needed. Off with
    // DB_TERMINATE_ORPHANED_SESSIONS=false (a pooler in between).
    final sessionEnder =
        probe.config.hasSection<DatabaseConfig>() &&
            probe.env.boolean('DB_TERMINATE_ORPHANED_SESSIONS', true)
        ? OrphanedSessionEnder(
            () => DatabaseManager(
              probe.config.section<DatabaseConfig>(),
              logger: probe.logger,
              drivers: probe._builder._databaseDrivers,
            ),
          )
        : null;
    // The probe is shut down once, whichever way serving ends; serve()
    // closes it itself.
    Future<void>? probeShutDown;
    Future<void> shutDownProbe() => probeShutDown ??= probe.shutdown();
    // A start that failed: the release is bounded then.
    var failed = false;
    // Completes when serveWith has released everything, for the
    // parent-gone path to exit only then.
    final released = Completer<void>();
    try {
      if (options.isolates <= 1) {
        // The server's stop, not a drain marked on its own
        // (Application.markDraining changes readiness only).
        probe._onServerStopping = onServerStopping;
      }
      if (roles.isNotEmpty || options.embedWorkers.isNotEmpty) {
        final workers = embedded = EmbeddedWorkers(
          factory,
          roles: roles,
          custom: options.embedWorkers,
          queueWorkers: options.embedQueue
              ? options.embedQueueWorkers
              : const <EmbeddedQueueWorkers>[],
          logger: probe.logger,
          commandRunner: commandRunner,
          coordinator: coordinator?.listen(),
          terminateSession: sessionEnder?.terminate,
          // As the HTTP workers get them: what the server runs, also
          // when `serve` flags rather than the environment said it.
          environment: {
            ...handed,
            'APP_ISOLATES': '${options.isolates}',
            'SERVER_EMBED_QUEUE': '${options.embedQueue}',
            'SERVER_EMBED_SCHEDULER': '${options.embedScheduler}',
            'SERVER_EMBED_WORKERS': options.embedWorkers.join(','),
            EmbeddedQueueWorkers.variable: options.embedQueueWorkers.join(';'),
          },
        );
        if (starting.takenOver case final takenOver?) {
          // A swap started this one beside the release that serves, whose
          // workers run: these begin when it has taken over, or never.
          await workers.startHeld(within: options.readyTimeout ~/ 2);
          unawaited(takenOver.then((_) => workers.release()));
        } else {
          await workers.start();
        }
      }
      if (starting.asked) {
        return 0;
      }
      // A child of APP_PROCESSES: drain and stop when the parent goes away.
      starting.onParentGone = () async {
        probe.logger.warning('Parent process is gone; stopping.');
        // One SHUTDOWN_TIMEOUT for all of it: the server and the workers,
        // then what serveWith releases. The process exits at its end in any
        // case, so an orphan never lingers.
        final clock = Stopwatch()..start();
        Duration left() {
          final rest = options.shutdownTimeout - clock.elapsed;
          return rest.isNegative ? Duration.zero : rest;
        }

        await Future.wait<void>([
          supervisor?.stop() ?? probe._engine?.stop() ?? Future<void>.value(),
          stopEmbedded(),
        ]).timeout(left(), onTimeout: () => const <void>[]);
        await released.future.timeout(left(), onTimeout: () {});
      };
      if (options.isolates <= 1) {
        probeShutDown = Future<void>.value();
        var code = 0;
        final memory = MemoryWatch(
          thresholds: options.memory,
          logger: probe.logger,
          restart: () async {
            code = MemoryThresholds.exitCode;
            await probe._engine?.stop();
          },
          setReady: (ready) => probe.markMemoryHigh(!ready),
        );
        // Not while it drains for another reason: that has its own code.
        probe.drainSignal.onDrain(memory.stop);
        probe._onServed = (engine) {
          forced = engine.stopCensus?.wasForced ?? false;
          if (engine.stoppedBySignal || code == MemoryThresholds.exitCode) {
            unawaited(codeOf(code).then(limitExit));
          }
        };
        try {
          await probe.serve(
            options: options,
            onStarted: (_) {
              starting.handOver();
              memory.start();
            },
          );
        } finally {
          memory.stop();
        }
        return await codeOf(code);
      }
      final logger = probe.logger;
      final hooks = probe._builder._supervisorHooks;
      if (hooks.isEmpty) {
        await shutDownProbe();
      }
      if (starting.asked) {
        return 0;
      }
      final started = supervisor = Supervisor(
        factory,
        options,
        logger: logger,
        coordinator: coordinator,
        environment: handed,
        // The embedded workers still use it until they have stopped:
        // closed below.
        ownsCoordinator: false,
        onStopping: onServerStopping,
        terminateSession: sessionEnder?.terminate,
      )..endingsBeside = embedded?.endings;
      unawaited(
        started.done.then((_) {
          if (started.stoppedBySignal ||
              started.exitCode == MemoryThresholds.exitCode) {
            unawaited(codeOf(started.exitCode).then(limitExit));
          }
        }),
      );
      Future<void> startWorkers() async {
        // It watches the signals from the moment it starts.
        final ready = started.start();
        starting.handOver();
        try {
          await ready;
        } on Object {
          if (!started.stoppedWhileStarting) {
            rethrow;
          }
        }
      }

      if (hooks.isEmpty) {
        await startWorkers();
        await started.done;
        return await codeOf(started.exitCode);
      }
      try {
        await startWorkers();
        if (started.stopping) {
          // Stopped while it started (the parent went away): no hook.
          await shutDownProbe();
          await started.done;
          return started.exitCode;
        }
      } on Object {
        // The workers are gone already (start() stops them); the hooks'
        // application would otherwise stay booted, and a timer it holds
        // would keep the process running after the failure (#442).
        await probe._releaseFailedStart();
        rethrow;
      }
      final stops = await _installSupervisorHooks(
        hooks,
        probe,
        started,
        logger,
      );
      if (stops.isEmpty) {
        // No hook kept anything running: no pool held for nothing.
        await shutDownProbe();
        await started.done;
        return await codeOf(started.exitCode);
      }
      started.onRollingRestart = (result) => unawaited(
        probe.container
            .make<EventDispatcher>()
            .dispatch(WorkersRestarted(result))
            .catchError((Object error, StackTrace stackTrace) {
              logger.error(
                'WorkersRestarted listener failed',
                error: error,
                stackTrace: stackTrace,
              );
            }),
      );
      await started.done;
      for (final stop in stops) {
        try {
          stop();
        } on Object catch (error, stackTrace) {
          logger.error(
            'Supervisor hook stop failed',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      await shutDownProbe();
      return await codeOf(started.exitCode);
    } on Object {
      failed = true;
      rethrow;
    } finally {
      // Serving has ended: the lifeline is not needed any more, and its
      // stdin would keep this process running after the stop. Each step
      // runs even when the one before it fails.
      try {
        await starting.close();
      } on Object catch (error, stackTrace) {
        probe.logger.error(
          'Stopping the parent process watch failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
      probe._onServerStopping = null;
      // A supervisor still serving (a hook's cleanup failed above) stops
      // before the coordinator it uses closes.
      try {
        await supervisor?.stop();
      } on Object catch (error, stackTrace) {
        probe.logger.error(
          'Stopping the supervisor failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
      try {
        await stopEmbedded();
      } on Object catch (error, stackTrace) {
        probe.logger.error(
          'Stopping the embedded workers failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
      try {
        await sessionEnder?.close();
      } on Object catch (error, stackTrace) {
        probe.logger.error(
          'Closing the connections that end killed workers\' sessions '
          'failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
      // A start that failed left the probe booted.
      try {
        await (failed ? probe._releaseFailedStart() : shutDownProbe());
      } on Object catch (error, stackTrace) {
        probe.logger.error(
          'Shutting down the application failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
      // The embedded workers listened on it (the application's own with
      // one isolate, whose port would keep the main isolate alive after the
      // server stopped; the supervisor's, which leaves it open for them).
      coordinator?.close();
      released.complete();
    }
  }

  /// Installs [hooks], each in a zone of its own, so an error in a hook
  /// or in what it starts (a timer, a stream) is logged rather than ending
  /// the main isolate; returns their stop functions. A hook's result goes
  /// through a completer made outside its zone: awaiting a future of the
  /// guarded zone from outside it would never see a hook's error, and
  /// serveWith would hang on a hook that throws (do not "simplify" it).
  ///
  /// A hook that is not done when [supervisor] has stopped is not waited for,
  /// and none after it runs. What it returns later is called at once.
  static Future<List<void Function()>> _installSupervisorHooks(
    List<SupervisorHook> hooks,
    Application probe,
    Supervisor supervisor,
    Logger logger,
  ) async {
    final stops = <void Function()>[];
    for (final hook in hooks) {
      void failed(Object error, StackTrace stackTrace) => logger.error(
        'Supervisor hook failed',
        error: error,
        stackTrace: stackTrace,
      );
      // Created outside the guarded zone: a future of an error zone never
      // hands its error to a listener outside it, so awaiting the hook's
      // own future would hang on a hook that throws.
      final installed = Completer<void Function()?>();
      runZonedGuarded(() {
        unawaited(() async {
          try {
            installed.complete(await hook(probe, supervisor));
          } on Object catch (error, stackTrace) {
            failed(error, stackTrace);
            installed.complete(null);
          }
        }());
      }, failed);
      // Who is first says so itself: a hook that ends with the server has
      // completed [installed] by the time that this goes on.
      final first = Completer<void>();
      var hasStopped = false;
      var isLate = false;
      unawaited(
        installed.future.then((stop) {
          if (stop != null) {
            isLate ? runZonedGuarded(stop, failed) : stops.add(stop);
          }
          if (!first.isCompleted) {
            first.complete();
          }
        }),
      );
      unawaited(
        supervisor.done.then((_) {
          hasStopped = true;
          if (!first.isCompleted) {
            isLate = true;
            first.complete();
          }
        }),
      );
      await first.future;
      if (isLate) {
        logger.warning(
          'The server has stopped while a supervisor hook was still at work. '
          'It is not waited for.',
        );
      }
      if (hasStopped) {
        break;
      }
    }
    return stops;
  }

  /// Boots, serves HTTP until the engine stops, then releases resources.
  /// [onStarted] fires once the socket is bound (used by workers to report
  /// readiness).
  ///
  /// A start that is refused releases the application, as a failed [boot]
  /// does: it cannot serve afterwards, and a second call throws a
  /// [StateError]. Build another.
  Future<void> serve({
    ServeOptions? options,
    void Function(ServerEngine engine)? onStarted,
  }) async {
    if (_serveFailure case final failure?) {
      throw StateError(
        'This application was released when it failed to serve, so it cannot '
        'serve again: build another. It had failed with: $failure',
      );
    }
    ExitBackstop.disarm(); // As [serveWith].
    final guard = ServeGuard()..app = this;
    // As [serveWith], which boots before it calls this.
    final starting = _booted || _supervised || options?.handleSignals == false
        ? null
        : (_startStop(given: options?.shutdownTimeout)..watchSignals());
    try {
      await _bootGuarded(guard);
      if (_releasing != null || (starting?.asked ?? false)) {
        // Shut down right after the boot: there is nothing left to serve.
        return await _closeResources();
      }
      await _serveOnce(guard, options, (engine) {
        starting?.handOver();
        onStarted?.call(engine);
      });
    } on _StoppedBeforeBooted {
      if (starting == null || !starting.asked) {
        rethrow;
      }
      await shutdown();
    } finally {
      await starting?.close();
    }
  }

  Future<void> _serveOnce(
    ServeGuard guard,
    ServeOptions? options,
    void Function(ServerEngine engine) onStarted,
  ) async {
    ServerEngine? engine;
    void Function()? stopWatchingPools;
    try {
      ensureAppKey();
      final resolved = options ?? ServeOptions.fromEnv(env);
      _ensureServeable(resolved);
      final metrics = container.make<AppMetrics>();
      _servedTimeout = resolved.shutdownTimeout;
      final serving = engine = _engine = ServerEngine(
        this,
        resolved,
        kernel: kernel,
        logger: logger,
        onShed: metrics.recordShed,
        onHandlerLimit: metrics.recordHandlerLimit,
        onWaiting: metrics.recordWaiting,
        onWriteFailure: metrics.recordWriteFailure,
        onUncaughtError: metrics.recordUncaughtError,
      );
      stopWatchingPools = resolved.maxQueueDelay == null
          ? null
          : _reportPoolWaits(serving);
      await serving.start();
      // Not when a stop came while the port was being bound: nothing
      // listens, and a worker must not report itself ready.
      if (serving.port != null) {
        guard.zone.run(() => onStarted(serving));
      }
      await serving.done;
    } on Object catch (error) {
      _serveFailure = error;
      onStartFailed?.call(error);
      // A start that fails (a setting refused, the port taken) closes what
      // boot opened, as a stop does; the failure is what is thrown. One
      // that fails once bound (onStarted threw) stops the listener first.
      stopWatchingPools?.call();
      try {
        await engine?.stop(force: true);
      } on Object catch (error, stackTrace) {
        logger.error(
          'Stopping the server after a failed serve failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
      _engine = null;
      await _releaseFailedStart();
      rethrow;
    }
    stopWatchingPools?.call();
    _engine = null;
    _onServed?.call(engine);
    await _closeResources();
  }

  /// Hands [engine] the wait for a pooled connection of every query and
  /// every transaction whose driver measured one, for the queue-delay limit
  /// ([ServerEngine.recordPoolWait]). A query inside a transaction, a
  /// savepoint and a driver without a pool (SQLite) measure none: their
  /// zero says nothing about the pool. Returns what stops it.
  void Function() _reportPoolWaits(ServerEngine engine) {
    final db = container.make<DatabaseManager>();
    final stopQueries = db.listenPoolWaits(
      engine.recordPoolWait,
      onlyCounts: true,
    );
    final stopTransactions = db.listenTransactions((event) {
      if (event is DbTransactionBeginning && event.poolWaitMeasured) {
        engine.recordPoolWait(event.poolWait);
      }
    });
    return () {
      stopQueries();
      stopTransactions();
    };
  }

  /// Has the memory of large buffers given back to the system once they are
  /// free ([NativeMemory.giveBack]), unless `MEMORY_GIVE_BACK=false`: for a
  /// process that runs for long. [serveWith] calls it, and so do the
  /// commands `queue:work`, `schedule:work` and `horizon`.
  @internal
  void giveBackMemory() {
    if (env.boolean('MEMORY_GIVE_BACK', true)) {
      NativeMemory.giveBack();
    }
  }

  /// Throws a [ConfigException] when this booted application runs with
  /// `APP_ENV=production` and no `APP_KEY`: call it before serving HTTP,
  /// since cookies, sessions, signed URLs, tokens and
  /// `Config.get('app.key')` would have no key. [serve] and [serveWith]
  /// call it before they bind, and so does a package that starts an HTTP
  /// server of its own (`horizon --dashboard`).
  ///
  /// A boot that does not serve (`migrate`, `db:seed`, `doctor`) only
  /// warns, so a deploy pipeline can still run them. A
  /// [serveBroadcastingOnly] server that does not answer
  /// `/broadcasting/auth` passes: it serves only what `REVERB_APP_SECRET`
  /// signs, as Laravel's `reverb:start`, which needs no `APP_KEY`.
  void ensureAppKey() {
    if (!config.section<AppConfig>().isProduction ||
        _broadcastingOnly?.auth == false) {
      return;
    }
    final key = env.maybeString('APP_KEY') ?? '';
    if (key.isEmpty) {
      throw ConfigException(
        'Invalid configuration:\n  - APP_KEY is not set while '
        'APP_ENV=production, so the server does not start: encryption, '
        'cookies, sessions, signed URLs and tokens need it. Run '
        '`dartisan key:generate` (or set APP_KEY in the environment).',
      );
    }
  }

  /// With several processes the `process` cache store, the coordinator's
  /// rate limits and the unique-job locks are per process: refuse unless
  /// they are on a shared store, or the operator accepts that.
  void _ensureProcessesShareState(int processes) {
    if (env.boolean('APP_PROCESSES_ALLOW_UNSHARED_STATE')) {
      return;
    }
    final unshared = storesNotShared(instances: false);
    if (unshared.isNotEmpty) {
      throw ConfigException(
        'APP_PROCESSES=$processes runs $processes separate processes, so '
        'state in these stores would not be shared between them: '
        '${unshared.join(', ')}. Point them at database or redis '
        '(CACHE_STORE, CACHE_LIMITER, QUEUE_UNIQUE_LOCK_STORE), or set '
        'APP_PROCESSES_ALLOW_UNSHARED_STATE=true to accept per-process '
        'caches, rate limits and locks.',
      );
    }
  }

  /// What a server with [isolates] HTTP isolates is told of a cache store
  /// it counts on that keeps its state in each isolate, as the store's
  /// [StateScope] says (the `memory` and `array` stores, or one of
  /// [ApplicationBuilder.withCacheStore] that is): `CACHE_STORE`, whose
  /// entries, or locks, then differ from isolate to isolate, and a
  /// `CACHE_LIMITER` that is set (unset, the coordinator counts for every
  /// isolate), `PENNANT_STORE=array` (the default with `APP_ENV=testing`),
  /// whose features differ from isolate to isolate, and the settings of
  /// the checks of [ApplicationBuilder.withIsolateState] (sessions kept in
  /// memory). Advice, not a refusal: the server logs it as a warning when
  /// it starts and `dartisan doctor` notes it, for a number of isolates as
  /// for `APP_ISOLATES=auto`. Empty for one isolate. A
  /// `QUEUE_UNIQUE_LOCK_STORE` of one isolate is refused when the server
  /// starts, so it is not here.
  List<IsolateScopedSetting> isolateLocalState(int isolates) {
    if (isolates <= 1) {
      return const [];
    }
    final cache = config.section<CacheConfig>();
    final manager = container.make<CacheManager>();
    // Each name once, as the store's scope says; one that cannot be built
    // says nothing here.
    final built = <String, CacheRepository?>{};
    CacheRepository? repository(String name) => built.putIfAbsent(name, () {
      try {
        return manager.store(name);
      } on Object {
        return null;
      }
    });
    StateScope? scope(String name, {bool locks = false}) {
      final found = repository(name);
      return (locks ? found?.lockStore ?? found?.store : found?.store)?.scope;
    }

    final store = cache.defaultStore;
    final entries = scope(store) == StateScope.isolate;
    final locks = scope(store, locks: true) == StateScope.isolate;
    final limiter = cache.limiter;
    return [
      if (entries || locks)
        (
          setting: 'CACHE_STORE=$store',
          advice:
              'With $isolates HTTP isolates, CACHE_STORE=$store '
              '${entries ? 'is' : 'locks are'} kept in each: '
              '${[if (entries) 'a value cached in one is not seen by another', if (locks) 'two of them can hold the same Cache.lock()'].join(', and ')}. Use CACHE_STORE=process on one machine, or '
              'database or redis for several.',
          scope: StateScope.isolate,
        ),
      // `process` is the coordinator's, whatever store has that name.
      if (limiter != null &&
          limiter != 'process' &&
          scope(limiter) == StateScope.isolate)
        (
          setting: 'CACHE_LIMITER=$limiter',
          advice:
              'With $isolates HTTP isolates, CACHE_LIMITER=$limiter counts '
              'rate limits in each, so a client can get up to $isolates '
              'times its limit. Leave CACHE_LIMITER unset (the coordinator '
              'counts for every isolate) or set it to process.',
          scope: StateScope.isolate,
        ),
      if (_bootedFeaturesAreIsolateLocal())
        (
          setting: 'PENNANT_STORE=array',
          advice:
              'With $isolates HTTP isolates, PENNANT_STORE=array keeps '
              'features in each: one activated for a user in one isolate '
              'can be inactive in another, and a random one changes '
              'between requests. Use PENNANT_STORE=database.',
          scope: StateScope.isolate,
        ),
      for (final kept in _packageIsolateState(env, booted: true))
        if (kept.scope == StateScope.isolate)
          (
            setting: kept.setting,
            advice: 'With $isolates HTTP isolates, ${kept.advice}',
            scope: StateScope.isolate,
          ),
    ];
  }

  /// What a server of [processes] processes (`APP_PROCESSES`) is told of
  /// state a package keeps in each isolate or each process, which then
  /// differs from process to process: `PENNANT_STORE=array` and the
  /// settings of the checks of [ApplicationBuilder.withIsolateState]
  /// (sessions in the `array` driver or the `process` store, MCP sessions
  /// in the `process` store). Advice, not a refusal: the server logs it
  /// once, in the process that starts the others, and `dartisan doctor`
  /// warns of it. The cache settings the server refuses with several
  /// processes (`CACHE_STORE`, `CACHE_LIMITER`,
  /// `QUEUE_UNIQUE_LOCK_STORE`) are not here. Empty for one process.
  List<IsolateScopedSetting> processLocalState(int processes) {
    if (processes <= 1) {
      return const [];
    }
    return [
      if (_bootedFeaturesAreIsolateLocal())
        (
          setting: 'PENNANT_STORE=array',
          advice:
              'With $processes processes, PENNANT_STORE=array keeps '
              'features in each: one activated for a user in one process '
              'can be inactive in another. Use PENNANT_STORE=database.',
          scope: StateScope.isolate,
        ),
      for (final kept in _packageIsolateState(env, booted: true))
        (
          setting: kept.setting,
          advice: 'With $processes processes, ${kept.advice}',
          scope: kept.scope,
        ),
    ];
  }

  /// Whether the features of the booted application are kept in each
  /// isolate (`PENNANT_STORE=array`).
  bool _bootedFeaturesAreIsolateLocal() {
    try {
      return container.make<FeatureManager>().store is ArrayFeatureStore;
    } on Object {
      return false;
    }
  }

  /// The settings among `CACHE_STORE`, `CACHE_LIMITER` and
  /// `QUEUE_UNIQUE_LOCK_STORE`, and the `idempotent(store:)` of routes, whose
  /// store `serveWith` refuses with `APP_PROCESSES` above 1, or with
  /// [instances] under `APP_CLUSTERED=true`, as `NAME=store`: by the
  /// [StateScope] of its values and locks, whatever its name. The processes
  /// share a [MachineCacheStore] too, the instances do not.
  /// A store that cannot be built is not named.
  /// `dartisan doctor` asks this too.
  @internal
  List<String> storesNotShared({required bool instances}) {
    bool unshared(String store, {bool locks = true}) =>
        !_storeIsShared(store, instances: instances, locks: locks);
    final cache = config.section<CacheConfig>();
    final locks = config.section<QueueConfig>().uniqueLockStore;
    final limiter = cache.limiter ?? 'process';
    return <String>[
      if (unshared(cache.defaultStore)) 'CACHE_STORE=${cache.defaultStore}',
      // `process` is the coordinator's, whatever store has that name; a
      // limiter counts in another without its locks.
      if (limiter == 'process' || unshared(limiter, locks: false))
        'CACHE_LIMITER=$limiter',
      if (unshared(locks)) 'QUEUE_UNIQUE_LOCK_STORE=$locks',
      for (final store in _idempotencyStores(router.routes))
        if (unshared(store)) 'idempotent(store: $store)',
    ];
  }

  /// Whether the cache store [name] loses its values when the process ends,
  /// as `dartisan doctor` asks. A store that cannot be built does not.
  @internal
  bool isVolatileStore(String name) => !_storeIsShared(name, instances: false);

  /// For the `dartisan doctor` of 1.31, which calls it and whose constraint on
  /// `daravel` admits this version: [isVolatileStore] is what asks.
  @internal
  bool isOwnSharedStore(String name) => !isVolatileStore(name);

  /// For the `dartisan doctor` of 1.31, as [isOwnSharedStore]: nothing is left
  /// to advise, since [storesNotShared] names such a store.
  @internal
  String? ownFileStoreAdvice(int processes) => null;

  /// `APP_CLUSTERED` (#734): several instances of this application serve
  /// together (replicas behind a load balancer), often each with
  /// `APP_PROCESSES=1`, where [_ensureProcessesShareState] does not run.
  /// `true` refuses stores kept in one process or on one machine (`file`:
  /// replicas seldom share its directory); unset, a production server
  /// with such stores logs one warning; `false` checks nothing.
  /// `APP_PROCESSES_ALLOW_UNSHARED_STATE=true` accepts them either way.
  /// Called in the parent of `APP_PROCESSES` after
  /// [_ensureProcessesShareState], or in a server of one process; and with
  /// [warns] false, which only refuses, in each child of several processes: a
  /// swap may have started it from a release whose `.env` its parent never
  /// read.
  void _ensureClusterSharesState({bool warns = true}) {
    final raw = env.maybeString('APP_CLUSTERED')?.trim() ?? '';
    final clustered = raw.isEmpty ? null : env.boolean('APP_CLUSTERED');
    if (clustered == false ||
        (clustered == null && !config.section<AppConfig>().isProduction)) {
      return;
    }
    final unshared = storesNotShared(instances: true);
    if (unshared.isEmpty || _allowsUnsharedState(strict: clustered == true)) {
      return;
    }
    if (clustered == true) {
      throw ConfigException(
        'APP_CLUSTERED=true says several instances of this application '
        'serve together, so state in these stores would not be shared '
        'between them: ${unshared.join(', ')}. Point them at database or '
        'redis (CACHE_STORE, CACHE_LIMITER, QUEUE_UNIQUE_LOCK_STORE), or set '
        'APP_PROCESSES_ALLOW_UNSHARED_STATE=true to accept caches, rate '
        'limits and locks of their own in every instance.',
      );
    }
    if (!warns) {
      return;
    }
    logger.warning(
      'APP_ENV=production with state that other instances would not see: '
      '${unshared.join(', ')}. If this app runs as several replicas, set '
      'APP_CLUSTERED=true (and point these at database or redis); if it is '
      'a single instance, set APP_CLUSTERED=false to silence this.',
    );
  }

  /// The disks of [ApplicationBuilder.withSharedDisk] that keep their files
  /// on one machine (a `LocalDisk`, or the `MemoryDisk` of
  /// `Storage.fake()`) where several instances may serve (#735), as
  /// `SETTING=disk` with what to do. With `APP_CLUSTERED=true` in every
  /// environment; unset, in production, as the warning of the stores; with
  /// `APP_CLUSTERED=false`, a value that is not a boolean (which serving
  /// refuses) or `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`, never. A disk
  /// named in `FILESYSTEM_SHARED_DISKS` (a volume every instance mounts),
  /// one not defined and one this cannot place (object storage, a disk of
  /// your own) are left out. `APP_PROCESSES` alone counts for nothing: its
  /// processes share the machine, and its disks. Advice, not a refusal: a
  /// server logs each as a warning when it starts, and `dartisan doctor`
  /// notes it.
  List<({String setting, String advice})> localDisksAcrossInstances() {
    final raw = env.maybeString('APP_CLUSTERED')?.trim() ?? '';
    final bool? clustered;
    try {
      clustered = raw.isEmpty ? null : env.boolean('APP_CLUSTERED');
    } on EnvException {
      return const [];
    }
    if (clustered == false ||
        (clustered == null && !config.section<AppConfig>().isProduction) ||
        _allowsUnsharedState(strict: false)) {
      return const [];
    }
    final storage = container.make<StorageManager>();
    final shared = config.section<StorageConfig>().sharedDisks;
    final named = <String>{};
    final kept = <({String setting, String advice})>[];
    for (final use in _builder._sharedDisks) {
      // Advice only: a setting or a disk that cannot be read or built is
      // for its own check, or its first use, to report, not for this to
      // stop a server over.
      final String name;
      try {
        name = use.disk(config);
      } on Object {
        continue;
      }
      if (shared.contains(name) || !named.add('${use.setting}=$name')) {
        continue;
      }
      final Disk disk;
      try {
        disk = storage.disk(name);
      } on Object {
        continue;
      }
      if (disk is! LocalDisk && disk is! MemoryDisk) {
        continue;
      }
      final setting = '${use.setting}=$name';
      kept.add((
        setting: setting,
        advice: clustered == true
            ? 'APP_CLUSTERED=true with $setting, a disk on this machine: '
                  '${use.holds} written by one instance are not on the others '
                  '(a link another instance serves answers 404, and the files '
                  'go with the instance). Use a disk every instance shares '
                  '(s3), or name it in FILESYSTEM_SHARED_DISKS if its '
                  'directory is a volume they all mount.'
            : 'APP_ENV=production with $setting, a disk on this machine: if '
                  'this app runs as several replicas, ${use.holds} written by '
                  'one are not on the others. Use a disk they share (s3) and '
                  'set APP_CLUSTERED=true, name it in FILESYSTEM_SHARED_DISKS '
                  'if they all mount its directory, or set '
                  'APP_CLUSTERED=false if it is a single instance.',
      ));
    }
    return kept;
  }

  /// Logs [localDisksAcrossInstances] as warnings: once per server, where
  /// [_ensureClusterSharesState] runs.
  void _warnOfLocalDisks() {
    for (final kept in localDisksAcrossInstances()) {
      logger.warning(kept.advice);
    }
  }

  /// `APP_PROCESSES_ALLOW_UNSHARED_STATE`. Not [strict], a value that is
  /// not a boolean reads as unset: only the warning reads it then, where
  /// 1.28 read nothing, so it must not stop a server that started there.
  bool _allowsUnsharedState({required bool strict}) {
    try {
      return env.boolean('APP_PROCESSES_ALLOW_UNSHARED_STATE');
    } on EnvException {
      if (strict) {
        rethrow;
      }
      return false;
    }
  }

  /// Registers the [ApplicationBuilder.withCoordinatorService] services
  /// on [coordinator] and returns it.
  Coordinator _registerCoordinatorServices(Coordinator coordinator) {
    for (final factory in _builder._coordinatorServices) {
      coordinator.register(factory());
    }
    return coordinator;
  }

  /// The names [ApplicationBuilder.withEmbeddedWorker] registered.
  Iterable<String> get embeddedWorkerNames => _builder._embeddedWorkers.keys;

  /// Why `serveWith` would refuse the embedded workers of [options], or
  /// null. For `dartisan doctor`.
  @internal
  String? embeddedWorkersRefusal(ServeOptions options) =>
      _refusal(() => _ensureEmbeddedWorkers(options.embedWorkers));

  /// Why `serveWith` would refuse to share an in-memory SQLite database
  /// with the isolates of [options], or null. For `dartisan doctor`.
  @internal
  String? inMemoryDatabaseRefusal(ServeOptions options) =>
      _refusal(() => _ensureDatabaseServeable(options));

  static String? _refusal(void Function() ensure) {
    try {
      ensure();
      return null;
    } on ConfigException catch (refused) {
      return refused.message;
    }
  }

  /// Refuses an embedded worker name nothing registered.
  void _ensureEmbeddedWorkers(List<String> names) {
    final unknown = [
      for (final name in names)
        if (!_builder._embeddedWorkers.containsKey(name)) name,
    ];
    if (unknown.isNotEmpty) {
      final known = _builder._embeddedWorkers.keys;
      throw ConfigException(
        'Unknown embedded worker [${unknown.join(', ')}] '
        '(serve --embed-worker, SERVER_EMBED_WORKERS); registered: '
        '${known.isEmpty ? 'none' : known.join(', ')}. Packages register '
        'theirs with ApplicationBuilder.withEmbeddedWorker.',
      );
    }
  }

  /// Why `serveWith` would refuse the queue settings with [options] once
  /// booted (a queue, or the values or locks of `QUEUE_UNIQUE_LOCK_STORE`,
  /// kept in one isolate, with several isolates or the embedded queue
  /// worker; a queue also with the embedded scheduler), or null. With
  /// `APP_PROCESSES` the process that starts the others refuses it before it
  /// starts them. For `dartisan doctor`.
  String? queueRefusal(ServeOptions options) {
    try {
      _ensureQueueServeable(options);
      return null;
    } on ConfigException catch (refused) {
      return refused.message;
    } on Object {
      // A queue or store that cannot be built: the boot or the server says
      // so, not this.
      return null;
    }
  }

  void _ensureServeable(ServeOptions resolved) {
    // Before a worker or a child process is started: each would refuse an
    // unknown DARAVEL_ENGINE only after its boot.
    selectHttpEngine(resolved.engine);
    _ensureQueueServeable(resolved);
    _ensureDatabaseServeable(resolved);
  }

  void _ensureDatabaseServeable(ServeOptions resolved) {
    final db = config.section<DatabaseConfig>();
    final connection = db.connections[db.defaultConnection];
    if (connection?.driver != 'sqlite' || connection?.database != ':memory:') {
      return;
    }
    if (resolved.isolates > 1) {
      throw ConfigException(
        'An in-memory SQLite database cannot be shared across '
        '${resolved.isolates} isolates (each isolate would get its own empty '
        'database). Use a file database or run with isolates: 1.',
      );
    }
    if (resolved.embedQueue || resolved.embedScheduler) {
      throw const ConfigException(
        'An in-memory SQLite database cannot be shared with the embedded '
        'queue or scheduler isolate. Use a file database.',
      );
    }
  }

  /// Queue state kept in one isolate cannot serve several isolates (HTTP
  /// workers, the embedded queue worker, the embedded scheduler): refuse it
  /// at start rather than let jobs or their locks go missing.
  void _ensureQueueServeable(ServeOptions resolved) {
    final isolates = resolved.isolates > 1;
    if (!isolates && !resolved.embedQueue && !resolved.embedScheduler) {
      return;
    }
    final where = [
      if (isolates) '${resolved.isolates} isolates',
      if (resolved.embedQueue) 'the embedded queue worker',
      if (resolved.embedScheduler) 'the embedded scheduler',
    ].join(' and ');
    final queue = config.section<QueueConfig>();
    final driver = container.make<QueueManager>().connection(
      queue.defaultConnection,
    );
    if (driver is! SyncQueue && driver.scope == StateScope.isolate) {
      throw ConfigException(
        'QUEUE_CONNECTION=${queue.defaultConnection} keeps its jobs in the '
        'isolate that dispatches them, so with $where they would never be '
        'processed (every embedded and every HTTP isolate has a queue of its '
        'own). Use the database or redis queue.',
      );
    }
    // Its values (the queue's signals) and its locks (unique jobs, the
    // scheduler's overlap locks), which a lock store of
    // CacheManager.extend can keep apart.
    final locks = container.make<CacheManager>().store(queue.uniqueLockStore);
    if (locks.scope == StateScope.isolate ||
        (locks.lockStore ?? locks.store).scope == StateScope.isolate) {
      throw ConfigException(
        'QUEUE_UNIQUE_LOCK_STORE=${queue.uniqueLockStore} keeps unique-job '
        'and debounce locks in one isolate, so with $where a unique job can '
        'be dispatched once per isolate and its lock is never released by '
        'the worker that runs it. Use process (the default), database or '
        'redis.',
      );
    }
  }

  /// Stops the server (if running) and releases resources: the providers
  /// that booted ([ServiceProvider.shutdown]), the hooks of
  /// [ApplicationBuilder.withShutdown] that still write or send
  /// ([ShutdownPhase.flush]), then what they use: the framework's own
  /// clients, the hooks that close one ([ShutdownPhase.close]), the
  /// database and the logger. The providers and the hooks of a phase go in
  /// reverse order, the last one added first.
  ///
  /// A log handler may still write to the database when it closes: what is
  /// opened for that is closed again, within the shutdown timeout
  /// (`SHUTDOWN_TIMEOUT`). The database opens no connection afterwards: work
  /// that still runs and asks for one gets a [StateError].
  ///
  /// Each of these runs also when one before it fails. The first failure is
  /// thrown once all have run, and any other is logged, or written to stderr
  /// once the log has closed.
  ///
  /// An application is released once: calls at the same time or later get
  /// the result of that release. A call during [boot] ends it after the step
  /// that runs, with a [StateError], and waits for what had booted to be
  /// released. A call from inside a boot step, a provider's
  /// [ServiceProvider.shutdown] or a hook returns at once, since the release
  /// comes after it or is what called it; one from inside a request returns
  /// once the server accepts no more connections, since the release waits
  /// for that request. After a [boot] that failed, which
  /// released all of this itself, it waits for that and writes out the log.
  Future<void> shutdown() async {
    if (identical(Zone.current[_releaseKey], this)) {
      return;
    }
    if (_booting case final booting? when !_booted) {
      _stopRequested = true;
      if (_releasing == null && _inBootStep) {
        return;
      }
      await booting.done;
      if (!_booted) {
        if (_hasLogger) {
          // What was logged since, such as why the boot failed. The callers
          // are reporting that failure: one of the log must not replace it.
          try {
            await logger.close();
          } on Object {
            // Nowhere left to report it.
          }
        }
        // What this call ended, it gets the result of; a boot that failed
        // has logged what its release could not do.
        return _closeResources();
      }
    }
    final engine = _engine;
    if (engine != null) {
      // The release comes once the requests have ended: one that waited for
      // it would wait for itself.
      final fromRequest = engine.askedFromRequest;
      await engine.stop();
      if (fromRequest) {
        return;
      }
    }
    // The one release: [serve], which returns after it, gets it too.
    await _closeResources();
  }

  /// Called once a server serving this application starts to stop, after
  /// [markDraining] (serveWith stops the embedded workers there).
  void Function()? _onServerStopping;

  /// Called once a server of this application has stopped, before the
  /// release (serveWith limits what follows there).
  void Function(ServerEngine engine)? _onServed;

  /// The shutdown timeout of the server that began to stop last, and what
  /// runs since then.
  (Duration, Stopwatch)? _serverStop;

  /// Tells this application its server has started to stop, within
  /// [timeout]: marks it draining, then calls what serveWith registered.
  /// For the server.
  @internal
  void serverStopping(Duration timeout) {
    _serverStop = (timeout, Stopwatch()..start());
    markDraining();
    _onServerStopping?.call();
  }

  /// Marks the application as draining; `/up` answers `503` from now on.
  void markDraining() {
    _draining = true;
    drainSignal.signal();
  }

  bool _memoryHigh = false;

  /// Makes `/up/ready` fail while the memory of the server is near its limit
  /// ([MemoryThresholds.failReadiness]); `/up` still passes: the server is
  /// alive, and answers what it gets.
  @internal
  void markMemoryHigh(bool high) => _memoryHigh = high;

  /// Completes when this application starts draining (long-lived responses
  /// such as server-sent events end on it).
  final DrainSignal drainSignal = DrainSignal();

  Future<void> _closeResources() async {
    if (await _release() case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// The one release of this application, once it has begun. It never
  /// fails: the first failure of a step is its value.
  Future<(Object, StackTrace)?>? _releasing;

  /// The close of the log, once it has begun.
  SharedResult<void>? _logClosing;

  /// Closes the log for the release, or for a start that is overdue
  /// ([_reportOverdue]), whichever comes first: a handler is not closed a
  /// second time while it still closes. Bound to this container, since
  /// before the boot has ended it is no root, and the facades in a handler
  /// would find another application, or none.
  Future<void> _closeLog() => (_logClosing ??= SharedResult<void>(
    () => container.runBound(logger.close),
  )).value;

  /// What the release is waiting for, null when for nothing.
  String? _releasingStep;

  /// Ends the process with [code] when something still keeps it running
  /// after its server, told to end, has stopped: what is left has as long as
  /// the requests had (two seconds more, as a worker of the supervisor).
  ///
  /// Given how long a child of a launcher has been [stopping], it ends one
  /// second before the launcher would kill it, so that [code] is heard: a
  /// killed child looks as if it had cut requests off.
  void _limitExit(ServeOptions options, int code, {Duration? stopping}) {
    final own = options.shutdownTimeout + const Duration(seconds: 1);
    final limit = stopping == null
        ? options.shutdownTimeout + const Duration(seconds: 2)
        : stopping < own
        ? own - stopping
        : Duration.zero;
    unawaited(
      ExitBackstop.arm(limit, code, () async {
        final step = _releasingStep;
        final held = step == null
            ? 'its process still runs: something of the application (a '
                  'timer, a listener, an open connection) keeps it'
            : 'it is still releasing $step';
        // Bound: after the release this container is no root.
        await container.runBound(() {
          logger.error(
            'The server has stopped, but ${limit.inSeconds} s later $held. '
            'The process ends now.',
          );
          return logger.close();
        });
      }).catchError(
        (Object error, StackTrace stackTrace) => logger.error(
          'The time the process has to end is not limited',
          error: error,
          stackTrace: stackTrace,
        ),
      ),
    );
  }

  /// Releases what the application holds, once, and returns the first
  /// failure; the others are logged. What works on its own stops first,
  /// then what still writes, then what both use.
  ///
  /// Every step runs, whichever one fails. After a start that failed there
  /// is a limit, [within]: no failure is returned, since the caller throws
  /// that of the start, but each is logged, and a step that takes longer is
  /// left behind while the next ones go on.
  Future<(Object, StackTrace)?> _release({Duration? within}) =>
      _releasing ??= runZoned<Future<(Object, StackTrace)?>>(
        // Bound to this container: after a failed boot it is no root, and
        // the facades in a hook would find another application, or none.
        () => container.runBound(() => _releaseAll(within)),
        zoneValues: {_releaseKey: this},
      );

  Future<(Object, StackTrace)?> _releaseAll(Duration? within) async {
    _stopRequested = true;
    final hooks = [..._builder._shutdownHooks.reversed];
    final clock = Stopwatch()..start();
    (Object, StackTrace)? first;
    var logClosed = false;
    Future<void> step(String what, FutureOr<void> Function() body) async {
      _releasingStep = what;
      try {
        final done = Future<void>.sync(body);
        if (within == null) {
          await done;
        } else {
          // At least a moment, also for the steps after a slow one.
          await done.timeout(_atLeastAMoment(within - clock.elapsed));
        }
      } on Object catch (error, stackTrace) {
        if (within == null && first == null) {
          first = (error, stackTrace);
        } else {
          _reportReleaseFailure(what, error, stackTrace, logClosed: logClosed);
        }
      }
      _releasingStep = null;
    }

    Future<void> runHooks(ShutdownPhase phase) async {
      for (final (hook, at) in hooks) {
        if (at == phase) {
          await step('a withShutdown hook', () => hook(container));
        }
      }
    }

    await step('the metrics', () {
      _metricsTimer?.cancel();
      _metricsTimer = null;
      _liveDoctor?.stop();
    });
    // What works on its own stops first: timers and loops started
    // outside requests (runDetached), then what the providers started,
    // so that the hooks after them write out all of what it left.
    await step(
      'the detached tasks',
      () => container.resolved<DetachedTasks>()?.cancelAll(),
    );
    while (_bootedProviders.isNotEmpty) {
      final provider = _bootedProviders.removeLast();
      await step('${provider.runtimeType}', () => provider.shutdown(container));
    }
    await runHooks(ShutdownPhase.flush);
    // A worker's last bulk calls (its final reports, records, metrics)
    // reach the coordinator before it says it exited (K1b), bounded;
    // after the last that make some.
    await step('the coordinator channel', () async {
      final channel = coordinator;
      if (channel is RemoteCoordinatorChannel) {
        await channel.flush();
      }
    });
    // Nothing sends any more: the clients close, those of the framework
    // before those of the packages, which some of them use (a broadcaster
    // on Redis).
    await step('the broadcasting server', () {
      // A server that stopped has told its connections to go. Nobody told
      // those of one that still runs (an engine of the caller's own), so no
      // wait for them.
      final within = switch (_serverStop) {
        (final timeout, final since) =>
          _connectionsLeaveWithin(timeout) - since.elapsed,
        null => Duration.zero,
      };
      return container.resolved<BroadcastManager>()?.server?.close(
        within: within,
      );
    });
    await step(
      'the broadcaster',
      () => container.resolved<Broadcaster>()?.close(),
    );
    await step(
      'the mailer',
      () => container.resolved<Mailer>()?.transport.close(),
    );
    await step(
      'the upstream proxy',
      () => container.resolved<UpstreamProxy>()?.close(),
    );
    await step(
      'the HTTP client',
      () => container.resolved<HttpClientFactory>()?.close(),
    );
    await runHooks(ShutdownPhase.close);
    // Not earlier: what a provider or a hook still writes out may hold one.
    await step(
      'the lock extensions',
      () => container.resolved<LockExtensions>()?.stop(),
    );
    await step(
      'the hashing isolates',
      () => container.resolved<HashManager>()?.close(),
    );
    await step('the Concurrency workers', () {
      final held = _holdsWorkers;
      _holdsWorkers = false;
      return Concurrency.releaseApplication(held: held);
    });
    await step(
      'the database connections',
      () => container.resolved<DatabaseManager>()?.closeAll(),
    );
    Container.removeRoot(container);
    // After the others, whose failures it takes; its own go to stderr. A
    // handler may still write to the database, over a new connection.
    await step('the logger', () {
      logClosed = true;
      return _hasLogger ? _closeLog() : null;
    });
    await step('the database connections opened since', () async {
      // Work that outlives the application (a job past its timeout) may
      // still ask for one, also from a manager made only then: nothing
      // would close it, and its socket would keep the process alive.
      container.extend<DatabaseManager>(
        (manager, _) => manager
          ..refuseConnections('the application has shut down')
          ..onCloseWarning = _writeToStderr,
      );
      // That work may also hold one it got meanwhile: a stop that waited for
      // it is no failure.
      final limit = _atLeastAMoment(_shutdownTimeout(_servedTimeout));
      await container.resolved<DatabaseManager>()?.closeAll().timeout(
        limit,
        onTimeout: () => _writeToStderr(
          'Shutdown: a database connection opened while the log closed is '
          'still in use after ${limit.inMilliseconds / 1000}s; leaving it '
          'behind.',
        ),
      );
    });
    return first;
  }

  /// What the connections of the broadcasting server have of the shutdown
  /// [timeout] to leave their channels. The rest is for what is released
  /// after them: a store that hangs keeps a leave waiting, and then its own
  /// close, which a database is given [DatabaseManager.closeTimeout] for. A
  /// worker still at it two seconds past [timeout] is killed. At least half
  /// is theirs.
  static Duration _connectionsLeaveWithin(Duration timeout) {
    final half = timeout ~/ 2;
    const rest = DatabaseManager.closeTimeout;
    return rest < half ? timeout - rest : half;
  }

  /// [left], or a moment when there is less.
  static Duration _atLeastAMoment(Duration left) {
    const moment = Duration(milliseconds: 500);
    return left > moment ? left : moment;
  }

  void _reportReleaseFailure(
    String what,
    Object error,
    StackTrace stackTrace, {
    required bool logClosed,
  }) {
    final message = 'Shutdown: releasing $what failed';
    try {
      if (_hasLogger && !logClosed) {
        logger.error(message, error: error, stackTrace: stackTrace);
      } else {
        // The boot failed before it read how to log, or the log has closed.
        _writeToStderr('$message: $error');
      }
    } on Object {
      // A log that fails, or an error that cannot say what it is, keeps
      // nothing from being released.
    }
  }

  static void _writeToStderr(String message) => stderr.writeln(message);
}

/// When a hook of [ApplicationBuilder.withShutdown] runs, which says what it
/// does: packages are added to the builder in any order, so the order of the
/// calls cannot tell which hook needs the client another one closes.
enum ShutdownPhase {
  /// It still writes or sends (buffered records, a last job, a message):
  /// every client is open.
  flush,

  /// It closes a client (a connection, a pool) that providers and other
  /// hooks may use: they are done.
  close,
}

/// Fluent builder mirroring Laravel's `Application::configure()`.
final class ApplicationBuilder {
  /// A builder of the application at [basePath].
  ApplicationBuilder({required this.basePath});

  /// The application's root directory.
  final String basePath;

  Map<String, String> _envOverrides = const <String, String>{};
  _RoutingConfig? _routing;
  final List<
    ({
      String directory,
      String prefix,
      Duration maxAge,
      bool? rescan,
      String buildDirectory,
    })
  >
  _static = [];
  // Every call adds one, run in order: packages (daravel_permission) add
  // middleware aliases, guards and gate hooks next to the application's.
  final List<void Function(MiddlewareRegistry middleware)> _middlewareConfigs =
      [];
  void Function(ExceptionHandler exceptions)? _exceptionsConfig;
  final List<void Function(AuthManager auth)> _authConfigs = [];
  final List<void Function(AuthorizationGate gate)> _policiesConfigs = [];
  final List<void Function(IdParsers ids)> _idsConfigs = [];
  final List<void Function(RateLimiter limiter)> _rateLimitsConfigs = [];
  final List<void Function(EventDispatcher events)> _eventsConfigs = [];
  final List<void Function(JobRegistry jobs)> _jobsConfigs = [];
  final List<void Function(Schedule schedule)> _scheduleConfigs = [];
  final List<JobDefinition> _jobs = <JobDefinition>[];
  final List<HealthCheck> _healthChecks = <HealthCheck>[];
  _UpstreamConfig? _upstream;
  bool _defaultHealthChecks = true;
  final List<ServiceProvider> _providers = <ServiceProvider>[];
  final List<void Function(Container container)> _bindings =
      <void Function(Container container)>[];
  final List<Migration> _migrations = <Migration>[];
  final Map<String, DatabaseDriverFactory> _databaseDrivers = {};
  final Map<String, CacheStore Function(Container c)> _cacheStores = {};
  final Map<String, ServerTransport Function(Env env)> _httpEngines = {};
  final List<
    ({
      String setting,
      String Function(ConfigRepository config) disk,
      String holds,
    })
  >
  _sharedDisks = [];
  final Map<String, QueueDriver Function(Container c)> _queueDrivers = {};
  final Map<
    String,
    BroadcastScaling Function(
      Container c,
      BroadcastConfig config,
      String server,
    )
  >
  _broadcastScaling = {};
  final List<(Future<void> Function(Container c), ShutdownPhase)>
  _shutdownHooks = [];
  final Map<String, ConnectionConfig Function(Env env)> _databaseConnections =
      {};
  final Map<String, MailTransport Function(MailConfig config)> _mailTransports =
      {};
  MailTheme Function(MailTheme defaults)? _mailTheme;
  final Map<String, NotificationChannel> _notificationChannels = {};
  ({
    void Function(ChannelRegistry channels)? channels,
    List<String> authMiddleware,
    String authPath,
    BroadcastAppProvider? apps,
  })?
  _broadcasting;
  final List<Seeder> _seeders = <Seeder>[];
  final List<ModelDefinition<Model>> _models = <ModelDefinition<Model>>[];
  final Map<String, Map<String, Object?>> _translations = {};

  /// Registers translation lines by locale (Laravel's `lang/<locale>/*.php`):
  /// `{'en': {'auth.failed': '...'}, 'id': {...}}`; nested maps become
  /// dotted keys. `lang/<locale>.json` files are loaded as well.
  ApplicationBuilder withTranslations(Map<String, Map<String, Object?>> lines) {
    for (final MapEntry(:key, :value) in lines.entries) {
      (_translations[key] ??= {}).addAll(value);
    }
    return this;
  }

  /// Registers the application's models (`bootstrap/models.dart`), read by
  /// `dartisan model:show` and `mcp:serve`.
  ApplicationBuilder withModels(List<ModelDefinition<Model>> models) {
    _models.addAll(models);
    return this;
  }

  /// Registers database seeders; the first one is the root seeder.
  ApplicationBuilder withSeeders(List<Seeder> seeders) {
    _seeders.addAll(seeders);
    return this;
  }

  /// Registers guards and user providers (`config/auth.php`). Several
  /// calls all apply, in order.
  ApplicationBuilder withAuth(void Function(AuthManager auth) configure) {
    _authConfigs.add(configure);
    return this;
  }

  /// Registers route parameter parsers for typed ids (`bootstrap/ids.dart`,
  /// opt-in), read by `request.param<T>(name)`. Several calls all apply,
  /// in order.
  ApplicationBuilder withIds(void Function(IdParsers ids) configure) {
    _idsConfigs.add(configure);
    return this;
  }

  /// Registers gates and policies (`Gate::define`, `Gate::policy`). Several
  /// calls all apply, in order.
  ApplicationBuilder withPolicies(
    void Function(AuthorizationGate gate) configure,
  ) {
    _policiesConfigs.add(configure);
    return this;
  }

  /// Registers event listeners and subscribers (`EventServiceProvider`).
  /// Several calls all apply, in order.
  ApplicationBuilder withEvents(
    void Function(EventDispatcher events) configure,
  ) {
    _eventsConfigs.add(configure);
    return this;
  }

  /// Registers job definitions (`bootstrap/jobs.dart`); [configure] may add
  /// more, e.g. queued listeners. Several calls all apply, in order.
  ApplicationBuilder withJobs(
    List<JobDefinition> jobs, {
    void Function(JobRegistry jobs)? configure,
  }) {
    _jobs.addAll(jobs);
    if (configure != null) {
      _jobsConfigs.add(configure);
    }
    return this;
  }

  /// Forwards every request Daravel has no route for, whatever its method,
  /// to [url] (`UPSTREAM_URL` when null): the Laravel application being
  /// migrated route by route (the strangler fig pattern). Migrated routes
  /// answer from Daravel; the rest stream through to Laravel unchanged.
  /// See `UpstreamProxy`.
  ///
  /// [shadowSampleRate] (`UPSTREAM_SHADOW_SAMPLE`) replays that share of the
  /// `GET` and `HEAD` requests Daravel answers to the upstream, after the
  /// response, and reports differences in shape. See `ShadowParityRunner`.
  /// [shadowCompare] `ShadowCompare.bytes` (`UPSTREAM_SHADOW_COMPARE=bytes`)
  /// compares the status, the headers (except [shadowIgnoreHeaders]) and the
  /// body byte for byte instead, after [shadowNormalizeKeys] blanks the JSON
  /// values that differ by design. [shadowFreshCookies]
  /// (`UPSTREAM_SHADOW_FRESH_COOKIES`) names the cookies compared by shape
  /// only, `*_session` matching any name with that suffix; it replaces
  /// `ShadowParityRunner.defaultFreshCookies` (`XSRF-TOKEN`, `*_session`).
  ApplicationBuilder withUpstream({
    String? url,
    bool preserveHost = false,
    List<String> stripResponseHeaders = const ['x-powered-by'],
    Duration timeout = const Duration(seconds: 60),
    double? shadowSampleRate,
    int? shadowMaxConcurrency,
    Set<String>? shadowIgnoreKeys,
    List<String> shadowExcept = const [],
    ShadowCompare? shadowCompare,
    Set<String>? shadowIgnoreHeaders,
    Set<String> Function(Request request)? shadowNormalizeKeys,
    Set<String>? shadowFreshCookies,
  }) {
    _upstream = _UpstreamConfig(
      url,
      preserveHost,
      stripResponseHeaders,
      timeout,
      shadowSampleRate,
      shadowMaxConcurrency,
      shadowIgnoreKeys,
      shadowExcept,
      shadowCompare,
      shadowIgnoreHeaders,
      shadowNormalizeKeys,
      shadowFreshCookies,
    );
    return this;
  }

  /// Adds readiness checks to `/up/ready`; [defaults] keeps the database
  /// and cache checks (unchanged when null, so a package adding its own
  /// check keeps the application's choice).
  ApplicationBuilder withHealthChecks(
    List<HealthCheck> checks, {
    bool? defaults,
  }) {
    _healthChecks.addAll(checks);
    _defaultHealthChecks = defaults ?? _defaultHealthChecks;
    return this;
  }

  /// Declares scheduled tasks (`routes/console.dart`). Several calls all
  /// apply, in order.
  ApplicationBuilder withSchedule(void Function(Schedule schedule) define) {
    _scheduleConfigs.add(define);
    return this;
  }

  /// Registers named rate limiters (`RateLimiter::for`). Several calls all
  /// apply, in order.
  ApplicationBuilder withRateLimits(
    void Function(RateLimiter limiter) configure,
  ) {
    _rateLimitsConfigs.add(configure);
    return this;
  }

  /// Each registers its section under its own type, so `section<T>()`
  /// finds it.
  final List<void Function(Env env, ConfigRepository config)> _configFactories =
      [];
  final List<ConfigCheck> _configChecks = <ConfigCheck>[];
  final List<_RegisteredIsolateCheck> _isolateStateChecks =
      <_RegisteredIsolateCheck>[];
  final List<SupervisorHook> _supervisorHooks = <SupervisorHook>[];
  LogLevel? _logLevel;

  /// Runs [hook] in the main isolate once the [Supervisor] of
  /// `serveWith` has started its workers (`APP_ISOLATES` > 1; never with
  /// one isolate): with the booted application of the main isolate (one
  /// connection to the signal store per process, not one per worker) and
  /// the supervisor, for instance to call [Supervisor.rollingRestart].
  ///
  /// A hook that needs that application after it returns **must** return a
  /// function, called at shutdown before the application closes: the
  /// application is kept only while at least one hook returned one, and is
  /// shut down at once (no pool held) when every hook returned null. Only
  /// while it is kept is [WorkersRestarted] dispatched through it; else a
  /// rolling restart is only logged. An error of a hook, while it is
  /// installed or later in what it started, and of its function, is
  /// logged: the server keeps serving.
  ApplicationBuilder withSupervisorHook(SupervisorHook hook) {
    _supervisorHooks.add(hook);
    return this;
  }

  /// Registers [check], which names the settings of a package whose state
  /// is kept in each isolate (sessions in memory, a store of its own) or
  /// in each process: a server whose `APP_ISOLATES` is `auto` or unset is
  /// held to one isolate for those of the isolate, as for
  /// `CACHE_STORE=memory`; one of a number of isolates warns of them when
  /// it starts, one of several processes of both (`dartisan doctor` notes
  /// them). See [IsolateStateQuery] for when it is asked.
  ///
  /// [settings] are the environment settings [check] answers for. The core
  /// tells of `SESSION_DRIVER`, `SESSION_STORE` and `MCP_SESSION_STORE`
  /// from the environment itself while no check answers for them, so that
  /// an older session or MCP package, which registers none, is held too.
  ApplicationBuilder withIsolateState(
    IsolateStateCheck check, {
    Iterable<String> settings = const [],
  }) {
    _isolateStateChecks.add((check: check, settings: settings.toSet()));
    return this;
  }

  /// Adds a configuration check run at boot (errors abort the boot).
  ApplicationBuilder withConfigCheck(ConfigCheck check) {
    _configChecks.add(check);
    return this;
  }

  /// Environment overrides with the highest precedence (tests, CLI flags).
  ApplicationBuilder withEnv(Map<String, String> overrides) {
    _envOverrides = <String, String>{..._envOverrides, ...overrides};
    return this;
  }

  /// Registers route callbacks. [api] routes are grouped under [apiPrefix];
  /// [health] registers the liveness endpoint (`null` disables it).
  ///
  /// [web] routes run [webMiddleware], as Laravel's `routes/web.php` runs
  /// the `web` group. Without it (`null`), they run the `web` middleware
  /// group when the application registers one before the routes are
  /// mounted at boot (in [withMiddleware], or in a service provider's
  /// `register` or `boot`; `withSession()` of `daravel_session` does:
  /// cookie encryption, the session and CSRF verification on unsafe
  /// methods), and nothing otherwise. When one of the web routes names
  /// the group or one of its middleware itself, none is mounted in it: each
  /// runs what it names, as before 1.29, and boot logs a notice. `const []`
  /// runs none; a list runs what it names instead (aliases, groups,
  /// instances). A route that names the group or one of its middleware
  /// again runs each middleware once (see [RouteEntry.middleware]); leave
  /// one out with [RouteEntry.withoutMiddleware] (`['csrf']` on a webhook).
  /// [api] routes, the health probes and [then] are not in it.
  ///
  /// [api] routes run [apiMiddleware] the same way, as Laravel's
  /// `routes/api.php` runs the `api` group: without it (`null`), the `api`
  /// middleware group when the application registers one by then, and
  /// nothing otherwise; `const []` runs none; a list runs what it names
  /// instead. The group is the outermost middleware of the api routes,
  /// which stay under [apiPrefix]. [web] routes, the health probes and
  /// [then] are not in it.
  ApplicationBuilder withRouting({
    void Function(Router router)? api,
    void Function(Router router)? web,
    List<Object>? apiMiddleware,
    List<Object>? webMiddleware,
    String apiPrefix = '/api',
    String? health = '/up',
    List<void Function(Router router)> then = const <void Function(Router)>[],
  }) {
    _routing = _RoutingConfig(
      api: api,
      web: web,
      apiMiddleware: apiMiddleware,
      webMiddleware: webMiddleware,
      apiPrefix: apiPrefix,
      health: health,
      then: then,
    );
    return this;
  }

  /// Serves the files under [directory] (relative to the base path, like
  /// Laravel's `public/`) at [prefix]: `withStatic('public', prefix:
  /// '/assets')` answers `/assets/neo.css` from `public/neo.css`, and
  /// `asset('neo.css')` gives `/assets/neo.css?v=<sha256 prefix>`.
  ///
  /// The directory is scanned at boot and only the files found are served,
  /// looked up by name (see [StaticFiles]). A request carrying the current
  /// version is cacheable for a year (`immutable`), any other for [maxAge].
  /// [rescan] (default: `APP_ENV=local`) picks up new and edited files
  /// without a restart. `dartisan static:hash` writes the versions for a
  /// production boot that reads no file. Several calls add directories.
  ApplicationBuilder withStatic(
    String directory, {
    String prefix = '/assets',
    Duration maxAge = const Duration(minutes: 5),
    bool? rescan,
    String buildDirectory = 'build',
  }) {
    _static.add((
      directory: directory,
      prefix: prefix,
      maxAge: maxAge,
      rescan: rescan,
      buildDirectory: buildDirectory,
    ));
    return this;
  }

  /// Configures middleware: global entries, aliases, groups, priority.
  /// Several calls all apply, in order.
  ApplicationBuilder withMiddleware(
    void Function(MiddlewareRegistry middleware) configure,
  ) {
    _middlewareConfigs.add(configure);
    return this;
  }

  /// Configures the exception handler (reporting and rendering). A second
  /// call takes the place of the first.
  ApplicationBuilder withExceptions(
    void Function(ExceptionHandler exceptions) configure,
  ) {
    _exceptionsConfig = configure;
    return this;
  }

  /// Registers services without a [ServiceProvider] class:
  ///
  /// ```dart
  /// .withBindings((c) {
  ///   c.singleton<PaymentGateway>((c) => MidtransGateway(c()));
  ///   c.scoped<TenantContext>((c) => TenantContext.of(c()));
  /// })
  /// ```
  ///
  /// Runs after the framework's own bindings (so it can replace one) and
  /// before the providers register (so they can use these).
  ApplicationBuilder withBindings(
    void Function(Container container) configure,
  ) {
    _bindings.add(configure);
    return this;
  }

  /// Registers service [providers].
  ApplicationBuilder withProviders(List<ServiceProvider> providers) {
    _providers.addAll(providers);
    return this;
  }

  /// Registers the driver for connections whose `driver` is [name], for
  /// example `withDatabaseDriver('mysql', MySqlDriver.fromConfig)` from
  /// package:daravel_mysql.
  ApplicationBuilder withDatabaseDriver(
    String name,
    DatabaseDriverFactory factory,
  ) {
    _databaseDrivers[name] = factory;
    return this;
  }

  /// Registers every driver of [drivers], by the connection `driver` it
  /// serves: the `databaseDrivers` registry of `bootstrap/database.dart`,
  /// which `dartisan model:sync` also reads without compiling the rest of
  /// the application:
  ///
  /// ```dart
  /// final databaseDrivers = <String, DatabaseDriverFactory>{
  ///   'mysql': MySqlDriver.fromConfig,
  ///   'mariadb': MySqlDriver.fromConfig,
  /// };
  /// ```
  ApplicationBuilder withDatabaseDrivers(
    Map<String, DatabaseDriverFactory> drivers,
  ) {
    _databaseDrivers.addAll(drivers);
    return this;
  }

  /// Adds a database connection [name] with its own settings, next to the
  /// ones `DB_*` configures; select it with `DB.table(t, connection: name)`
  /// or a model's `connection:`. [connection] reads the environment:
  ///
  /// ```dart
  /// .withDatabaseConnection(
  ///   'legacy',
  ///   (env) => ConnectionConfig.fromUrl(env.string('LEGACY_DB_URL')),
  /// )
  /// ```
  ApplicationBuilder withDatabaseConnection(
    String name,
    ConnectionConfig Function(Env env) connection,
  ) {
    _databaseConnections[name] = connection;
    return this;
  }

  /// Registers a mail transport for `MAIL_MAILER=[name]`, for example one
  /// that calls a provider's HTTP API.
  ApplicationBuilder withMailTransport(
    String name,
    MailTransport Function(MailConfig config) transport,
  ) {
    _mailTransports[name] = transport;
    return this;
  }

  /// Changes the look of markdown and notification mail, starting from
  /// Laravel's default theme with `APP_NAME` and `APP_URL`:
  /// `.withMailTheme((theme) => theme.copyWith(primary: '#4f46e5'))`.
  ApplicationBuilder withMailTheme(
    MailTheme Function(MailTheme defaults) theme,
  ) {
    _mailTheme = theme;
    return this;
  }

  /// Serves Laravel Echo and Laravel's broadcasting, as Laravel Reverb
  /// does, on this server's port: the Pusher protocol at `/app/{key}`, its
  /// HTTP API at `/apps/{id}/...`, and `/broadcasting/auth` for private and
  /// presence channels, which [channels] authorizes (Laravel's
  /// `routes/channels.php`). Needs REVERB_APP_ID, REVERB_APP_KEY and
  /// REVERB_APP_SECRET, or [apps].
  ///
  /// [apps] serves several Pusher applications on this server, as Reverb's
  /// `reverb.apps.apps` (each with its own key, secret, origins and
  /// limits; their channels are apart): `ListAppProvider([...])`, or a
  /// provider reading them from a table. Without it the server serves the
  /// one application of the `REVERB_APP_*` settings, as before.
  ApplicationBuilder withBroadcasting({
    void Function(ChannelRegistry channels)? channels,
    List<String> authMiddleware = const ['auth'],
    String authPath = '/broadcasting/auth',
    BroadcastAppProvider? apps,
  }) {
    _broadcasting = (
      channels: channels,
      authMiddleware: authMiddleware,
      authPath: authPath,
      apps: apps,
    );
    return this;
  }

  BroadcastAppProvider Function(Container c)? _broadcastApps;

  /// The applications the Pusher server of [withBroadcasting] serves, made
  /// at boot from the container (configuration loaded): what
  /// `daravel_reverb`'s `withReverb()` gives (`REVERB_APPS`, a table).
  /// `withBroadcasting(apps:)`, when given, wins.
  ApplicationBuilder withBroadcastApps(
    BroadcastAppProvider Function(Container c) factory,
  ) {
    _broadcastApps = factory;
    return this;
  }

  /// Registers notification channel [name] (Slack, SMS, push, ...).
  ApplicationBuilder withNotificationChannel(
    String name,
    NotificationChannel channel,
  ) {
    _notificationChannels[name] = channel;
    return this;
  }

  /// Registers the [migrations] (`bootstrap/migrations.dart`).
  ApplicationBuilder withMigrations(List<Migration> migrations) {
    _migrations.addAll(migrations);
    return this;
  }

  /// Registers the HTTP engine [name] (`DARAVEL_ENGINE=[name]`,
  /// experimental, #762): [factory] makes the [ServerTransport] a server
  /// of this application serves through, from its environment. A
  /// package's extension does it for you, as package:daravel_native's
  /// `withNativeEngine()`. `io` is `dart:io`'s, and not a name to register.
  @experimental
  ApplicationBuilder withHttpEngine(
    String name,
    ServerTransport Function(Env env) factory,
  ) {
    ServerTransport.checkName(name);
    _httpEngines[name] = factory;
    return this;
  }

  /// Registers the cache store [name] (`CACHE_STORE=[name]`, and the
  /// `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE` that name it), for
  /// example package:daravel_redis's `redis`.
  ApplicationBuilder withCacheStore(
    String name,
    CacheStore Function(Container c) factory,
  ) {
    _cacheStores[name] = factory;
    return this;
  }

  /// Declares that the disk [setting] names (as [disk] reads it from the
  /// configuration) [holds] files that every instance of a clustered
  /// application must see: media files, exports a link serves later,
  /// uploads. A server warns, and `dartisan doctor` notes, when that disk
  /// keeps its files on one machine
  /// ([Application.localDisksAcrossInstances], #735). The default disk is
  /// not counted on its own, since every project starts with
  /// `FILESYSTEM_DISK=local`; an application that keeps such files there
  /// declares it:
  ///
  /// ```dart
  /// .withSharedDisk(
  ///   'FILESYSTEM_DISK',
  ///   (config) => config.section<StorageConfig>().defaultDisk,
  ///   holds: 'uploads',
  /// )
  /// ```
  ApplicationBuilder withSharedDisk(
    String setting,
    String Function(ConfigRepository config) disk, {
    required String holds,
  }) {
    _sharedDisks.add((setting: setting, disk: disk, holds: holds));
    return this;
  }

  /// Registers the queue connection [name] (`QUEUE_CONNECTION=[name]`).
  ApplicationBuilder withQueueDriver(
    String name,
    QueueDriver Function(Container c) factory,
  ) {
    _queueDrivers[name] = factory;
    return this;
  }

  /// Registers what several broadcasting servers share through for
  /// `REVERB_SCALING_DRIVER=[name]` (`database` is built in). `server` is
  /// this server's name (`REVERB_SERVER_ID`).
  ApplicationBuilder withBroadcastScaling(
    String name,
    BroadcastScaling Function(
      Container c,
      BroadcastConfig config,
      String server,
    )
    factory,
  ) {
    _broadcastScaling[name] = factory;
    return this;
  }

  /// Runs [hook] when the application shuts down, before the database
  /// closes, and after a boot that failed. It closes what was made, so it
  /// asks for it with `c.resolved<T>()`, null for what never was:
  ///
  /// ```dart
  /// .withShutdown((c) async => c.resolved<Search>()?.close(),
  ///     phase: ShutdownPhase.close)
  /// ```
  ///
  /// [phase] says what the hook does. One that still writes or sends (the
  /// default, [ShutdownPhase.flush]) runs while every client is open; one
  /// that closes a client others use is [ShutdownPhase.close]. That holds
  /// whatever the order of the builder's calls. Within a phase the last hook
  /// added runs first.
  ///
  /// The hooks run after the providers are shut down
  /// ([ServiceProvider.shutdown]). One that throws does not keep the others
  /// from running ([Application.shutdown]).
  ApplicationBuilder withShutdown(
    Future<void> Function(Container c) hook, {
    ShutdownPhase phase = ShutdownPhase.flush,
  }) {
    _shutdownHooks.add((hook, phase));
    return this;
  }

  final Map<String, EmbeddedWorkerEntry> _embeddedWorkers = {};
  final List<CoordinatorService Function()> _coordinatorServices = [];

  /// Registers an embedded isolate named [name] that runs [entry] beside
  /// the HTTP server when `serve --embed-worker=<name>` (or
  /// `SERVER_EMBED_WORKERS`) asks for it, as `--embed-queue` runs the queue
  /// worker: its own application from `createApp`, booted, the server's
  /// coordinator, and the same respawn, crash backoff and stop. Packages
  /// use it (`daravel_horizon`'s supervisor). [name] is lower case letters,
  /// digits, `-` and `_`, other than `queue` and `scheduler`.
  ApplicationBuilder withEmbeddedWorker(
    String name,
    EmbeddedWorkerEntry entry,
  ) {
    if (!RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(name) ||
        name == EmbeddedRole.queue.name ||
        name == EmbeddedRole.scheduler.name) {
      throw ArgumentError.value(
        name,
        'name',
        'An embedded worker name is lower case letters, digits, - and _, '
            'other than queue and scheduler.',
      );
    }
    _embeddedWorkers[name] = entry;
    return this;
  }

  /// Registers a coordinator service built by [factory] on the process's
  /// coordinator, in every topology: the application's own coordinator
  /// with one isolate (tests included), the supervisor's with several, and
  /// so the embedded workers' too. A [WorkerAwareService] hears when a
  /// worker isolate exits. Worker isolates reach it through
  /// `CoordinatorChannel.call(service.name, op, args)`.
  ApplicationBuilder withCoordinatorService(
    CoordinatorService Function() factory,
  ) {
    _coordinatorServices.add(factory);
    return this;
  }

  /// Registers an additional typed configuration section.
  ApplicationBuilder withConfig<T extends ConfigSection>(
    T Function(Env env) factory,
  ) {
    _configFactories.add((env, config) => config.register<T>(factory(env)));
    return this;
  }

  /// Minimum log level (defaults to `debug`).
  ApplicationBuilder withLogLevel(LogLevel level) {
    _logLevel = level;
    return this;
  }

  /// Creates the (not yet booted) application.
  Application create() => Application._(this);
}

final class _UpstreamConfig {
  const _UpstreamConfig(
    this.url,
    this.preserveHost,
    this.stripResponseHeaders,
    this.timeout,
    this.shadowSampleRate,
    this.shadowMaxConcurrency,
    this.shadowIgnoreKeys,
    this.shadowExcept,
    this.shadowCompare,
    this.shadowIgnoreHeaders,
    this.shadowNormalizeKeys,
    this.shadowFreshCookies,
  );

  final String? url;
  final bool preserveHost;
  final List<String> stripResponseHeaders;
  final Duration timeout;
  final double? shadowSampleRate;
  final int? shadowMaxConcurrency;
  final Set<String>? shadowIgnoreKeys;
  final List<String> shadowExcept;
  final ShadowCompare? shadowCompare;
  final Set<String>? shadowIgnoreHeaders;
  final Set<String> Function(Request request)? shadowNormalizeKeys;
  final Set<String>? shadowFreshCookies;
}

/// The Pusher server's activity as `/metrics` series
/// (`reverb_connections`, `reverb_channels`, `reverb_messages_total`,
/// `reverb_fanout_seconds`, `reverb_rejected_total`).
final class _ReverbMetrics extends PusherObserver {
  _ReverbMetrics(this._metrics);

  final AppMetrics _metrics;

  @override
  void connectionOpened(String app) => _metrics.recordReverbConnection(app, 1);

  @override
  void connectionClosed(String app) => _metrics.recordReverbConnection(app, -1);

  @override
  void subscribed(String app, String channel) => _metrics
      .recordReverbSubscription(app, PusherObserver.channelType(channel), 1);

  @override
  void unsubscribed(String app, String channel) => _metrics
      .recordReverbSubscription(app, PusherObserver.channelType(channel), -1);

  @override
  void received(String app) => _metrics.recordReverbMessage(app, 'in');

  @override
  void sent(String app) => _metrics.recordReverbMessage(app, 'out');

  @override
  void published(String app, Duration took) =>
      _metrics.recordReverbFanout(app, took);

  @override
  void rejected(String app, String reason) =>
      _metrics.recordReverbRejected(reason, app: app);
}

/// The warning for a login that met a stored hash `HASH_VERIFY` refuses
/// ([HashManager.onRefusedHash]): the login is answered like any failed
/// one, so the log is where an operator learns of it. One line a minute at
/// most in an isolate, naming the two drivers and `HASH_VERIFY`, never a
/// hash, an account or a credential.
void Function(HashDriver stored, HashDriver configured) _refusedHashWarning(
  Container container,
) {
  final warning = ThrottledReporter(
    (drivers, skipped) => container.make<Logger>().warning(
      'A login failed because the stored password hash uses $drivers, and '
      'HASH_VERIFY refuses that. Set HASH_VERIFY=false to accept such '
      'hashes and have them rehashed at login.'
      '${skipped == 0 ? '' : ' ($skipped more since the last warning)'}',
    ),
    interval: const Duration(minutes: 1),
  );
  return (stored, configured) => warning(
    'the ${stored.name} driver while HASH_DRIVER is ${configured.name}',
  );
}

/// The warning for a login that met a stored argon2id hash above the
/// memory bound ([HashManager.onHashAboveMemoryBound]): the login is
/// answered like any failed one, so the log is where an operator learns of
/// it. One line a minute at most in an isolate, with the two numbers and
/// nothing of the account, the hash or the credentials.
void Function(int storedMemory, int bound) _memoryBoundWarning(
  Container container,
) {
  final warning = ThrottledReporter(
    (numbers, skipped) => container.make<Logger>().warning(
      'A login failed because the stored argon2id hash asks for $numbers '
      'KiB. Raise ARGON_MEMORY to read such hashes.'
      '${skipped == 0 ? '' : ' ($skipped more since the last warning)'}',
    ),
    interval: const Duration(minutes: 1),
  );
  return (storedMemory, bound) =>
      warning('$storedMemory KiB of memory, above the bound of $bound');
}

/// `current_password` from the auth module: the password of the guard's
/// user, checked by the hasher (Laravel's validateCurrentPassword).
final class _AuthCurrentPassword implements CurrentPasswordVerifier {
  const _AuthCurrentPassword(this._auth, this._hash);

  final AuthManager _auth;
  final HashManager _hash;

  @override
  Future<bool> verify(String password, {String? guard}) async {
    final hashed = (await _auth.user<Authenticatable>(guard: guard))
        ?.authPassword;
    if (hashed == null || hashed.isEmpty) {
      return false;
    }
    return _hash.check(password, hashed);
  }
}

/// `Rule::can` from the auth module: the gate, for the current user.
final class _GateAbilities implements AbilityChecker {
  const _GateAbilities(this._gate);

  final AuthorizationGate _gate;

  @override
  Future<bool> allows(String ability, List<Object?> arguments) =>
      _gate.allows(ability, arguments);
}

/// Whether the application is down, for what runs without a request: the
/// queue workers before each job, the scheduler before each task.
///
/// The `down` file is looked at every time. A store is asked at most once a
/// second, whatever it said and also when it said nothing: a busy worker
/// does not ask it for each job, nor a scheduler that waits five seconds for
/// it for each task. All who ask during a read get the answer of that one.
/// One that does not end is given up after five seconds: the next may run
/// beside it, and what it says later counts for nothing. A store that cannot
/// be read, or does not answer in time, keeps the state read last, as
/// `PreventRequestsDuringMaintenance` does: an outage must not send the
/// workers into the migration they were held for. Before any read has
/// succeeded the application counts as down.
final class _MaintenanceWatch {
  _MaintenanceWatch(this._driver, this._logger);

  final MaintenanceModeDriver Function() _driver;
  final Logger Function() _logger;

  static const Duration _interval = Duration(seconds: 1);
  static const Duration _readTimeout = Duration(seconds: 5);

  /// Null before any read succeeded.
  bool? _down;
  final Stopwatch _sinceRead = Stopwatch();
  bool _failing = false;
  SharedResult<bool>? _reading;

  Future<bool> isDown() async {
    // Never so for the file, which is no store.
    if (_reading == null &&
        _sinceRead.isRunning &&
        _sinceRead.elapsed < _interval) {
      return _down ?? true;
    }
    final MaintenanceModeDriver driver;
    try {
      driver = _driver();
    } on Object catch (error, stackTrace) {
      // Its cache store cannot be made.
      return _unread('driver', error, stackTrace);
    }
    if (driver is FileBasedMaintenanceMode) {
      return driver.file.active;
    }
    final reading = _reading ??= SharedResult.detached(() async {
      try {
        return await _read(driver);
      } finally {
        _reading = null;
      }
    }, name: 'maintenance state');
    return reading.value;
  }

  Future<bool> _read(MaintenanceModeDriver driver) async {
    try {
      final down = _down = await driver.active().timeout(_readTimeout);
      _startInterval();
      if (_failing) {
        _failing = false;
        _logger().notice(
          'Maintenance mode: the ${driver.runtimeType} can be read again; the '
          'application is ${down ? 'down' : 'up'}.',
        );
      }
      return down;
    } on Object catch (error, stackTrace) {
      return _unread('${driver.runtimeType}', error, stackTrace);
    }
  }

  void _startInterval() => _sinceRead
    ..reset()
    ..start();

  /// What counts while nobody can say: what was read last.
  bool _unread(String driver, Object error, StackTrace stackTrace) {
    _startInterval();
    if (!_failing) {
      _failing = true;
      _logger().error(
        'Maintenance mode: the $driver could not be read; '
        'queue workers and scheduled tasks '
        '${_down == false ? 'go on' : 'wait'} until it can be read.',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return _down ?? true;
  }
}

/// The application's maintenance driver, resolved at its first use: the
/// middleware is built before providers run.
final class _DeferredMaintenanceMode implements MaintenanceModeDriver {
  _DeferredMaintenanceMode(this._resolve, this._logger);

  final MaintenanceModeDriver Function() _resolve;
  final Logger Function() _logger;

  /// Whether the entry read last had no payload.
  bool _unreadable = false;

  @override
  Future<bool> active() => _resolve().active();

  @override
  Future<Map<String, Object?>?> read() async {
    final state = await _resolve().read();
    // No payload that `dartisan down` writes is empty.
    final unreadable = state != null && state.isEmpty;
    if (unreadable && !_unreadable) {
      _warn();
    }
    _unreadable = unreadable;
    return state;
  }

  /// Said once: the health routes answer, so nothing else tells why the
  /// site is down. A logger that fails is ignored: the state was read.
  void _warn() {
    try {
      _logger().warning(
        'Maintenance mode: the application is down by an entry that cannot '
        'be read (cache key ${CacheBasedMaintenanceMode.laravelKey}). Its '
        'options have no effect, the secret included. `dartisan up` removes '
        'it.',
      );
    } on Object {
      // Nowhere to report it.
    }
  }

  @override
  Future<void> activate(Map<String, Object?> payload) =>
      _resolve().activate(payload);

  @override
  Future<bool> deactivate() => _resolve().deactivate();
}
